package com.rnota.rollback

import com.rnota.boot.BootCoordinator
import com.rnota.resolver.BundleResolution
import com.rnota.store.AtomicWriteCrashPoint
import com.rnota.store.BundleState
import com.rnota.store.BundleStore
import com.rnota.store.BundleStoreConfig
import com.rnota.store.BundleStoreException
import com.rnota.store.ControllableFileIo
import com.rnota.store.FileIo
import com.rnota.store.SimulatedCrashException
import com.rnota.watchdog.BootWatchdog
import com.rnota.watchdog.BootWatchdogConfig
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** Rejected releases and the sequence mark. Mirrored by `ReleaseMemoryTests.swift`. */
class ReleaseMemoryTest {
  @get:Rule
  val tmp = TemporaryFolder()

  private lateinit var otaDir: File
  private var folders = 0

  @Before
  fun setUp() {
    reset()
  }

  @Test
  fun stateFromSchemaVersion1_loadsWithTheSamePointersAndNoMemory() {
    commit("rel-a")
    commit("rel-b")
    stateFile().writeText(
      """{"schemaVersion":1,"installedBinaryVersion":"1.0.0","activeSlot":"rel-a","pendingSlot":"rel-b","previousSlot":null}""",
    )
    val expected =
      BundleState(installedBinaryVersion = "1.0.0", activeSlot = "rel-a", pendingSlot = "rel-b")

    assertEquals(expected.copy(schemaVersion = 1), store().peekState())
    assertEquals(expected, store().loadState())
    assertEquals(expected, store().peekState())
    assertTrue(stateFile().readText().startsWith("""{"schemaVersion":2,"""))
  }

  @Test
  fun unusableMemoryValues_areDroppedWithoutLosingPointers() {
    commit("rel-a")
    stateFile().writeText(
      """{"schemaVersion":2,"installedBinaryVersion":null,"activeSlot":"rel-a","pendingSlot":null,""" +
        """"previousSlot":null,"highestStagedSequence":-4,""" +
        """"rejectedReleases":"zz,${hash('a')},,${hash('A')}",""" +
        """"slotReleases":"../x=${hash('b')},rel-a=nothex,rel-b=${hash('c')},junk"}""",
    )

    val state = store().loadState()

    assertEquals("rel-a", state.activeSlot)
    assertNull(state.highestStagedSequence)
    assertEquals(listOf(hash('a')), state.rejectedReleases)
    assertEquals(mapOf("rel-b" to hash('c')), state.slotReleases)
  }

  @Test
  fun staging_writesPointerMarkAndHashInOneWrite() {
    commit("rel-a")
    val io = CrashOnWrite(number = 0, point = AtomicWriteCrashPoint.NONE)

    store(io).stagePendingRelease("rel-a", 7, hash('a'))

    assertEquals(1, io.writes)
    assertStaged(store().peekState(), pending = "rel-a", mark = 7, releases = mapOf("rel-a" to hash('a')))
  }

  @Test
  fun staging_refusesStaleRejectedInUseAndMalformedReleases() {
    confirm("rel-a", 5)
    commit("rel-b")
    store().saveState(store().peekState().copy(rejectedReleases = listOf(hash('d'))))
    val before = stateFile().readBytes()

    for (sequence in longArrayOf(1, 5)) {
      assertThrows(BundleStoreException.StaleSequence::class.java) {
        store().stagePendingRelease("rel-b", sequence, hash('b'))
      }
    }
    assertThrows(BundleStoreException.ReleaseRejected::class.java) {
      store().stagePendingRelease("rel-b", 6, hash('d'))
    }
    assertThrows(BundleStoreException.SlotInUse::class.java) {
      store().stagePendingRelease("rel-a", 6, hash('b'))
    }
    for (sequence in longArrayOf(0, -1, MAX_SEQUENCE + 1)) {
      assertThrows(BundleStoreException.InvalidRelease::class.java) {
        store().stagePendingRelease("rel-b", sequence, hash('b'))
      }
    }
    for (bad in listOf("", "abc", hash('A'), hash('a') + "\n")) {
      assertThrows(BundleStoreException.InvalidRelease::class.java) {
        store().stagePendingRelease("rel-b", 6, bad)
      }
    }
    assertThrows(BundleStoreException.SlotNotFound::class.java) {
      store().stagePendingRelease("rel-none", 6, hash('b'))
    }
    assertArrayEquals(before, stateFile().readBytes())

    store().stagePendingRelease("rel-b", MAX_SEQUENCE, hash('b'))
    assertEquals(MAX_SEQUENCE, store().peekState().highestStagedSequence)
  }

  @Test
  fun staging_keepsHashesOnlyForSlotsThatCanStillRun() {
    confirm("rel-a", 1)
    confirm("rel-b", 2)
    stage("rel-c", 3)
    stage("rel-d", 4)

    assertEquals(
      mapOf("rel-a" to hashOf("rel-a"), "rel-b" to hashOf("rel-b"), "rel-d" to hashOf("rel-d")),
      store().peekState().slotReleases,
    )
  }

  @Test
  fun killDuringStaging_leavesEitherTheOldStateOrTheWholeNewOne() {
    for (point in CRASH_POINTS) {
      reset()
      confirm("rel-a", 1)
      commit("rel-b")
      val before = store().peekState()

      assertThrows(SimulatedCrashException::class.java) {
        store(CrashOnWrite(1, point)).stagePendingRelease("rel-b", 2, hashOf("rel-b"))
      }

      val after = store().loadState()
      if (point == AtomicWriteCrashPoint.AFTER_RENAME) {
        assertStaged(
          after,
          pending = "rel-b",
          mark = 2,
          releases = mapOf("rel-a" to hashOf("rel-a"), "rel-b" to hashOf("rel-b")),
        )
      } else {
        assertEquals(before, after)
      }
    }
  }

  @Test
  fun crashLoop_recordsTheReleaseAndRefusesItAgain() {
    confirm("rel-a", 1)
    stage("rel-bad", 2)
    repeat(3) { launch() }

    val state = store().peekState()
    assertEquals("rel-a", state.activeSlot)
    assertEquals(listOf(hashOf("rel-bad")), state.rejectedReleases)
    assertEquals(2L, state.highestStagedSequence)

    commit("rel-bad-again")
    assertThrows(BundleStoreException.ReleaseRejected::class.java) {
      store().stagePendingRelease("rel-bad-again", 3, hashOf("rel-bad"))
    }
    // The way out of a false rollback: publish again, which signs a new sequence and hash.
    store().stagePendingRelease("rel-bad-again", 3, hashOf("rel-bad-again"))
    assertEquals("rel-bad-again", store().peekState().pendingSlot)
  }

  @Test
  fun rollback_needsNothingFromTheSlot() {
    confirm("rel-a", 1)
    condemn("rel-bad", 2)
    File(otaDir, "slots/rel-bad/manifest.json").writeText("not a manifest")
    File(otaDir, "slots/rel-bad/assets").deleteRecursively()

    launch()

    assertRolledBack("rel-a", listOf(hashOf("rel-bad")))
  }

  @Test
  fun rollback_recordsASlotWhoseBundleIsGone() {
    confirm("rel-a", 1)
    condemn("rel-bad", 2)
    File(otaDir, "slots/rel-bad/bundle.hbc").delete()

    launch()

    assertRolledBack("rel-a", listOf(hashOf("rel-bad")))
  }

  @Test
  fun rollback_recordsEvenWhenThePointersAreAlreadyAtTheTarget() {
    condemn("rel-bad", 1)
    File(otaDir, "slots/rel-bad/bundle.hbc").delete()

    launch()

    assertRolledBack(null, listOf(hashOf("rel-bad")))
  }

  @Test
  fun rollback_withoutARecordedHashStillRollsBack() {
    confirm("rel-a", 1)
    commit("rel-bad")
    store().setPendingSlot("rel-bad")
    launch()
    repeat(2) { watchdog().beginBoot("rel-bad") }

    launch()

    assertRolledBack("rel-a", emptyList())
  }

  @Test
  fun rollback_rejectsNothingWhenTheWatchdogNamesNoSlot() {
    confirm("rel-a", 1)
    confirm("rel-b", 2)
    watchdog().reset()
    repeat(3) { watchdog().beginBoot() }

    RollbackEngine(store(), watchdog()).rollbackIfNeeded()

    assertRolledBack("rel-a", emptyList())
  }

  @Test
  fun explicitRetreat_rejectsNothingAndKeepsTheMark() {
    for (toEmbedded in listOf(false, true)) {
      reset()
      confirm("rel-a", 1)
      confirm("rel-b", 2)
      val engine = RollbackEngine(store(), watchdog())

      if (toEmbedded) engine.rollbackToEmbedded() else engine.rollbackToPrevious()

      val state = store().peekState()
      assertEquals(if (toEmbedded) null else "rel-a", state.activeSlot)
      assertEquals(emptyList<String>(), state.rejectedReleases)
      assertEquals(2L, state.highestStagedSequence)
      commit("rel-old")
      assertThrows(BundleStoreException.StaleSequence::class.java) {
        store().stagePendingRelease("rel-old", 2, hash('e'))
      }
    }
  }

  @Test
  fun explicitRetreatFromACondemnedRelease_stillRejectsIt() {
    confirm("rel-a", 1)
    condemn("rel-bad", 2)

    RollbackEngine(store(), watchdog()).rollbackToEmbedded()

    assertEquals(listOf(hashOf("rel-bad")), store().peekState().rejectedReleases)
  }

  @Test
  fun killAtEveryRollbackWrite_recordsTheReleaseExactlyOnce() {
    // 1: the target, in boot.json. 2: state.json. 3: the watchdog reset, in boot.json.
    for (write in 1..3) {
      for (point in CRASH_POINTS) {
        reset()
        confirm("rel-a", 1)
        condemn("rel-bad", 2)
        val io = CrashOnWrite(write, point)

        assertThrows(SimulatedCrashException::class.java) {
          RollbackEngine(store(io), watchdog(io)).rollbackIfNeeded()
        }
        launch()
        launch()

        assertRolledBack("rel-a", listOf(hashOf("rel-bad")))
      }
    }
  }

  @Test
  fun fullList_dropsTheOldestFirst() {
    val old = (0 until 20).map { it.toString().padStart(64, '0') }
    confirm("rel-a", 1)
    condemn("rel-bad", 2)
    store().saveState(store().peekState().copy(rejectedReleases = old))

    launch()

    assertEquals(old.drop(1) + hashOf("rel-bad"), store().peekState().rejectedReleases)
  }

  @Test
  fun binaryUpdate_clearsTheMarkAndTheRejectedReleases() {
    confirm("rel-a", 1)
    condemn("rel-bad", 9)
    launch()
    assertEquals(9L, store().peekState().highestStagedSequence)

    launch(version = "2.0.0")

    assertEquals(BundleState(installedBinaryVersion = "2.0.0"), store().peekState())
    commit("rel-new")
    store(version = "2.0.0").stagePendingRelease("rel-new", 1, hashOf("rel-bad"))
  }

  private fun assertStaged(
    state: BundleState,
    pending: String,
    mark: Long,
    releases: Map<String, String>,
  ) {
    assertEquals(pending, state.pendingSlot)
    assertEquals(mark, state.highestStagedSequence)
    assertEquals(releases, state.slotReleases)
  }

  private fun assertRolledBack(
    active: String?,
    rejected: List<String>,
  ) {
    val state = store().peekState()
    assertEquals(active, state.activeSlot)
    assertNull(state.pendingSlot)
    assertNull(state.previousSlot)
    assertEquals(rejected, state.rejectedReleases)
    assertFalse(watchdog().requiresRollback())
    assertNull(watchdog().currentState().rollbackTarget)
  }

  private fun reset() {
    otaDir = tmp.newFolder("ota-${folders++}")
    store().initialize()
  }

  private fun stateFile() = File(otaDir, "state.json")

  private fun store(
    io: FileIo = FileIo.DEFAULT,
    version: String = "1.0.0",
  ) = BundleStore(BundleStoreConfig(otaDirectory = otaDir, installedBinaryVersion = version, fileIo = io))

  private fun watchdog(io: FileIo = FileIo.DEFAULT) =
    BootWatchdog(BootWatchdogConfig(otaDirectory = otaDir, maxFailedAttempts = 2, fileIo = io))

  /** One process launch. */
  private fun launch(version: String = "1.0.0"): Pair<BootCoordinator, BundleResolution> {
    val coordinator = BootCoordinator(store(version = version), watchdog())
    return coordinator to coordinator.prepareLaunch()
  }

  private fun commit(id: String) {
    store().createSlot(id).bundleFile.writeBytes(byteArrayOf(0x01))
  }

  private fun stage(
    id: String,
    sequence: Long,
  ) {
    commit(id)
    store().stagePendingRelease(id, sequence, hashOf(id))
  }

  private fun confirm(
    id: String,
    sequence: Long,
  ) {
    stage(id, sequence)
    assertTrue(launch().first.notifyAppReady())
  }

  /** Promotes [id] and lets it fail until the watchdog asks for a rollback. */
  private fun condemn(
    id: String,
    sequence: Long,
  ) {
    stage(id, sequence)
    launch()
    repeat(2) { watchdog().beginBoot(id) }
    assertTrue(watchdog().requiresRollback())
  }

  private fun hash(digit: Char) = digit.toString().repeat(64)

  /** A distinct, well-formed hash for each slot name. */
  private fun hashOf(id: String) =
    java.security.MessageDigest
      .getInstance("SHA-256")
      .digest(id.toByteArray())
      .joinToString("") { "%02x".format(it) }

  /** Dies at [point] of write [number], counting from 1; other writes go through. */
  private class CrashOnWrite(
    private val number: Int,
    private val point: AtomicWriteCrashPoint,
  ) : FileIo by FileIo.DEFAULT {
    var writes = 0

    override fun writeAtomic(
      target: File,
      temporary: File,
      bytes: ByteArray,
    ) {
      writes++
      val io = if (writes == number) ControllableFileIo(crashPoint = point) else FileIo.DEFAULT
      io.writeAtomic(target, temporary, bytes)
    }
  }

  private companion object {
    const val MAX_SEQUENCE = 9_007_199_254_740_991L
    val CRASH_POINTS = AtomicWriteCrashPoint.entries - AtomicWriteCrashPoint.NONE
  }
}
