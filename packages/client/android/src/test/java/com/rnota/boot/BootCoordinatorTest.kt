package com.rnota.boot

import com.rnota.resolver.BundleResolution
import com.rnota.resolver.BundleSource
import com.rnota.rollback.RollbackEngine
import com.rnota.store.AtomicWriteCrashPoint
import com.rnota.store.BundleState
import com.rnota.store.BundleStore
import com.rnota.store.BundleStoreConfig
import com.rnota.store.BundleStoreException
import com.rnota.store.BundleStoreUnloadedTest
import com.rnota.store.ControllableFileIo
import com.rnota.store.FileIo
import com.rnota.watchdog.BootStatus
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
import kotlin.concurrent.thread
import java.io.IOException

/** Each `launch` builds new objects, like a new process. Mirrored by `BootCoordinatorTests.swift`. */
class BootCoordinatorTest {
  @get:Rule
  val tmp = TemporaryFolder()

  private lateinit var otaDir: File

  @Before
  fun setUp() {
    otaDir = tmp.newFolder("ota")
    store().initialize()
  }

  @Test
  fun nothingStaged_bootsEmbeddedAndRecordsNothing() {
    val (coordinator, result) = launch()
    assertEmbedded(result)
    assertFalse(coordinator.notifyAppReady())
    assertEquals(0, watchdog().currentState().bootAttempt)
  }

  @Test
  fun stagedUpdate_isPromotedAndRecordedBeforeItsPathIsReturned() {
    stage("rel-a")
    val (_, result) = launch()
    assertOta("rel-a", result)
    assertPointers(active = "rel-a", pending = null, previous = null)
    assertEquals(BootStatus.PENDING, watchdog().currentStatus())
    assertEquals("rel-a", watchdog().currentState().bootSlot)
  }

  @Test
  fun notifyAppReady_confirmsTheLaunchedSlot() {
    stage("rel-a")
    val (coordinator, _) = launch()
    assertTrue(coordinator.notifyAppReady())
    assertEquals(BootStatus.CONFIRMED, watchdog().currentStatus())
    assertEquals("rel-a", watchdog().currentState().confirmedSlot)
  }

  @Test
  fun confirmedSlot_becomesPreviousOfTheNextUpdate() {
    confirm("rel-a")
    stage("rel-b")
    assertOta("rel-b", launch().second)
    assertPointers(active = "rel-b", pending = null, previous = "rel-a")
  }

  @Test
  fun unconfirmedSlot_neverBecomesPrevious() {
    confirm("rel-a")
    stage("rel-b")
    launch()
    stage("rel-c")
    assertOta("rel-c", launch().second)
    assertPointers(active = "rel-c", pending = null, previous = "rel-a")
  }

  @Test
  fun crashingUpdate_rollsBackToTheLastConfirmedSlot() {
    confirm("rel-a")
    stage("rel-b")
    assertOta("rel-b", launch().second)
    assertOta("rel-b", launch().second)

    val (coordinator, result) = launch()
    assertOta("rel-a", result)
    assertPointers(active = "rel-a", pending = null, previous = null)
    assertEquals(BootStatus.PENDING, watchdog().currentStatus())
    assertTrue(coordinator.notifyAppReady())
    assertOta("rel-a", launch().second)
  }

  @Test
  fun crashingFirstUpdate_rollsBackToEmbedded() {
    stage("rel-a")
    launch()
    launch()
    assertEmbedded(launch().second)
    assertPointers(active = null, pending = null, previous = null)
    assertEmbedded(launch().second)
  }

  @Test
  fun confirmedSlotThatStartsCrashing_isNoLongerTrusted() {
    confirm("rel-a")
    launch()
    launch()
    assertEmbedded(launch().second)
    assertNull(watchdog().currentState().confirmedSlot)
  }

  @Test
  fun newUpdate_doesNotInheritTheFailuresOfTheOneItReplaces() {
    confirm("rel-a")
    stage("rel-b")
    launch()
    launch() // rel-b now has one failure.
    stage("rel-c")

    assertOta("rel-c", launch().second)
    assertEquals(0, watchdog().currentState().consecutiveFailures)
    assertOta("rel-c", launch().second)
    assertOta("rel-a", launch().second)
  }

  @Test
  fun stagingTheActiveSlot_onlyClearsPending() {
    confirm("rel-a")
    store().saveState(store().peekState().copy(pendingSlot = "rel-a"))
    assertOta("rel-a", launch().second)
    assertPointers(active = "rel-a", pending = null, previous = null)
  }

  @Test
  fun stagingThePreviousSlot_doesNotListItTwice() {
    confirm("rel-a")
    stage("rel-b")
    launch()
    store().setPendingSlotAfterLoad("rel-a")

    assertOta("rel-a", launch().second)
    assertPointers(active = "rel-a", pending = null, previous = null)
  }

  @Test
  fun explicitRollback_thenNotifyAppReady_confirmsNothing() {
    stage("rel-a")
    val (coordinator, _) = launch()
    RollbackEngine(store(), watchdog()).rollbackToEmbedded()
    assertFalse(coordinator.notifyAppReady())
    assertEquals(BootStatus.IDLE, watchdog().currentStatus())
  }

  @Test
  fun storeBinaryUpdate_invalidatesEveryOtaPointer() {
    confirm("rel-a")
    stage("rel-b")

    assertEmbedded(launch(version = "2.0.0").second)
    val state = store().peekState()
    assertEquals(BundleState(installedBinaryVersion = "2.0.0"), state)
    assertNull(watchdog().currentState().confirmedSlot)
    assertTrue(store().hasCommittedBundle("rel-a"))
    assertEmbedded(launch(version = "2.0.0").second)
  }

  @Test
  fun storeBinaryUpdate_thatCannotBePersisted_bootsEmbedded() {
    confirm("rel-a")
    val io = ControllableFileIo().apply { failWriteWithDiskFull = true }

    assertEmbedded(launch(version = "2.0.0", storeIo = io).second)
    assertPointers(active = "rel-a", pending = null, previous = null)
    assertEmbedded(launch(version = "2.0.0").second)
    assertPointers(active = null, pending = null, previous = null)
  }

  @Test
  fun promotionWriteFailure_keepsTheActiveSlotAndTheStagedUpdate() {
    confirm("rel-a")
    stage("rel-b")
    val io = ControllableFileIo().apply { failWriteWithDiskFull = true }

    assertOta("rel-a", launch(storeIo = io).second)
    assertPointers(active = "rel-a", pending = "rel-b", previous = null)
    assertOta("rel-b", launch().second)
    assertPointers(active = "rel-b", pending = null, previous = "rel-a")
  }

  @Test
  fun crashAfterPromotionRename_stillRecordsTheNewSlot() {
    confirm("rel-a")
    stage("rel-b")
    val io = ControllableFileIo().apply { crashPoint = AtomicWriteCrashPoint.AFTER_RENAME }

    assertOta("rel-b", launch(storeIo = io).second)
    assertEquals("rel-b", watchdog().currentState().bootSlot)
    assertEquals(0, watchdog().currentState().consecutiveFailures)
  }

  @Test
  fun rollbackWriteFailure_bootsEmbeddedNotTheBadSlot() {
    confirm("rel-a")
    stage("rel-b")
    launch()
    launch()
    val io = ControllableFileIo().apply { failWriteWithDiskFull = true }

    assertEmbedded(launch(storeIo = io).second)
    assertOta("rel-a", launch().second)
  }

  @Test
  fun attemptThatCannotBeRecorded_blocksAnUnconfirmedSlot() {
    stage("rel-a")
    val io = ControllableFileIo().apply { failWriteWithDiskFull = true }

    val (coordinator, result) = launch(watchdogIo = io)
    assertEmbedded(result)
    assertFalse(coordinator.notifyAppReady())
  }

  @Test
  fun attemptThatCannotBeRecorded_stillRunsAConfirmedSlot() {
    confirm("rel-a")
    val io = ControllableFileIo().apply { failWriteWithDiskFull = true }
    assertOta("rel-a", launch(watchdogIo = io).second)
  }

  @Test
  fun notifyAppReady_reportsAPersistenceFailure() {
    stage("rel-a")
    val io = ControllableFileIo()
    val (coordinator, _) = launch(watchdogIo = io)
    io.failWriteWithDiskFull = true
    assertThrows(BundleStoreException.DiskFull::class.java) { coordinator.notifyAppReady() }
  }

  @Test
  fun unreadableState_bootsEmbeddedAndLeavesTheRollbackDue() {
    makeRollbackDue()
    val bootFile = File(otaDir, "boot.json")
    val before = bootFile.readBytes()

    val (coordinator, result) = launch(storeIo = BundleStoreUnloadedTest.UnreadableState)
    assertEmbedded(result)
    assertFalse(coordinator.notifyAppReady())
    assertArrayEquals(before, bootFile.readBytes())
    assertPointers(active = "rel-b", pending = null, previous = "rel-a")

    assertOta("rel-a", launch().second)
    assertPointers(active = "rel-a", pending = null, previous = null)
  }

  @Test
  fun unreadableState_failsEveryRollbackCall() {
    makeRollbackDue()
    val bootFile = File(otaDir, "boot.json")
    val before = bootFile.readBytes()
    val engine = RollbackEngine(store(BundleStoreUnloadedTest.UnreadableState), watchdog())
    val calls =
      listOf<() -> Unit>(
        { engine.currentRollbackDecision() },
        { engine.canRollback() },
        { engine.rollbackIfNeeded() },
        { engine.rollbackToPrevious() },
        { engine.rollbackToEmbedded() },
      )

    calls.forEach { assertThrows(BundleStoreException.IoFailure::class.java) { it() } }

    assertArrayEquals(before, bootFile.readBytes())
    assertPointers(active = "rel-b", pending = null, previous = "rel-a")
  }

  @Test
  fun unreadableBootState_bootsEmbeddedAndKeepsTheCounters() {
    confirm("rel-a")
    stage("rel-b")
    launch()
    launch() // rel-b now has one failure.
    val before = bootFile().readBytes()

    val (coordinator, result) = launch(watchdogIo = UnreadableBoot())
    assertEmbedded(result)
    assertFalse(coordinator.notifyAppReady())
    assertArrayEquals(before, bootFile().readBytes())

    // The third unconfirmed launch: only possible if the earlier two are still counted.
    assertOta("rel-a", launch().second)
  }

  @Test
  fun unreadableBootState_neitherPromotesNorRunsAConfirmedSlot() {
    confirm("rel-a")
    stage("rel-b")
    val before = bootFile().readBytes()

    assertEmbedded(launch(watchdogIo = UnreadableBoot()).second)

    assertArrayEquals(before, bootFile().readBytes())
    assertPointers(active = "rel-a", pending = "rel-b", previous = null)
    assertEquals("rel-a", watchdog().currentState().confirmedSlot)
  }

  @Test
  fun anySingleFailedBootStateRead_givesTheEmbeddedBundle() {
    confirm("rel-a")
    assertEveryFailedReadGivesEmbedded()
    stage("rel-b")
    assertEveryFailedReadGivesEmbedded()
  }

  @Test
  fun unreadableBootState_failsEveryWatchdogAndRollbackCall() {
    makeRollbackDue()
    val before = bootFile().readBytes()
    val watchdog = watchdog(UnreadableBoot())
    val engine = RollbackEngine(store(), watchdog)
    val calls =
      listOf<() -> Unit>(
        { watchdog.beginBoot("rel-b") },
        { watchdog.markBootSuccessful() },
        { watchdog.beginRollback("rel-a") },
        { watchdog.reset() },
        { watchdog.reset(forgetConfirmed = true) },
        { watchdog.requiresRollback() },
        { watchdog.currentStatus() },
        { watchdog.currentState() },
        { engine.currentRollbackDecision() },
        { engine.rollbackIfNeeded() },
        { engine.rollbackToPrevious() },
        { engine.rollbackToEmbedded() },
      )

    calls.forEach { assertThrows(Exception::class.java) { it() } }

    assertArrayEquals(before, bootFile().readBytes())
    assertPointers(active = "rel-b", pending = null, previous = "rel-a")
  }

  @Test
  fun notifyAppReady_doesNotOverwriteABootStateItCannotRead() {
    stage("rel-a")
    val io = UnreadableBoot(broken = false)
    val (coordinator, _) = launch(watchdogIo = io)
    val before = bootFile().readBytes()
    io.broken = true

    assertThrows(Exception::class.java) { coordinator.notifyAppReady() }

    assertArrayEquals(before, bootFile().readBytes())
  }

  /** Fails the first read of `boot.json`, then the second, and so on until none is left. */
  private fun assertEveryFailedReadGivesEmbedded() {
    var failing = 1
    while (true) {
      val before = bootFile().readBytes()
      val io = UnreadableBoot(onlyRead = failing)
      val result = launch(watchdogIo = io).second
      if (io.reads < failing) {
        assertEquals(BundleSource.OTA, result.source)
        break
      }
      assertEmbedded(result)
      assertArrayEquals("failed read $failing", before, bootFile().readBytes())
      failing++
    }
    assertTrue(failing > 1)
    assertTrue(launch().first.notifyAppReady())
  }

  /** Android only: a platform class missing on an old device surfaces as an Error. */
  @Test
  fun missingPlatformClass_onFirstLaunch_givesEmbedded() {
    File(otaDir, "boot.json").delete()
    val (coordinator, result) = launch(storeIo = MissingClassOnWrite)
    assertEmbedded(result)
    assertFalse(coordinator.notifyAppReady())
  }

  @Test
  fun missingPlatformClass_withAnUpdateInstalled_givesEmbedded() {
    confirm("rel-a")
    assertEmbedded(launch(storeIo = MissingClassOnWrite, watchdogIo = MissingClassOnWrite).second)
    assertEmbedded(launch(watchdogIo = MissingClassOnRead).second)
  }

  private object MissingClassOnWrite : FileIo by FileIo.DEFAULT {
    override fun writeAtomic(
      target: File,
      temporary: File,
      bytes: ByteArray,
    ): Unit = throw NoClassDefFoundError("java/nio/file/Files")
  }

  private object MissingClassOnRead : FileIo by FileIo.DEFAULT {
    override fun readBytes(file: File): ByteArray = throw NoClassDefFoundError("java/nio/file/Files")
  }

  private fun bootFile(): File = File(otaDir, "boot.json")

  /** Fails reads of `boot.json`: all of them while [broken], or only read number [onlyRead]. */
  private class UnreadableBoot(
    var broken: Boolean = true,
    private val onlyRead: Int? = null,
  ) : FileIo by FileIo.DEFAULT {
    var reads = 0

    override fun readBytes(file: File): ByteArray {
      if (file.name == "boot.json") {
        reads++
        if (if (onlyRead == null) broken else reads == onlyRead) {
          throw IOException("simulated read failure")
        }
      }
      return FileIo.DEFAULT.readBytes(file)
    }
  }

  /** `rel-b` is active, `rel-a` is the fallback and the watchdog requires a rollback. */
  // A reload is another prepareLaunch on the coordinator the process already has.

  @Test
  fun reload_runsTheStagedSlot_andCountsAnAttemptForIt() {
    confirm("rel-a")
    val (coordinator, _) = launch()
    assertTrue(coordinator.notifyAppReady(coordinator.launchCount))
    stage("rel-b")
    assertTrue(coordinator.requestReload(coordinator.launchCount))

    assertOta("rel-b", coordinator.prepareLaunch())
    assertEquals("rel-b", watchdog().currentState().bootSlot)
    assertEquals(BootStatus.PENDING, watchdog().currentStatus())
    assertPointers(active = "rel-b", pending = null, previous = "rel-a")
  }

  @Test
  fun releaseThatCrashesAfterAReload_rollsBack() {
    confirm("rel-a")
    val (coordinator, _) = launch()
    assertTrue(coordinator.notifyAppReady())
    stage("rel-b")

    // The reload is the first attempt, the start after the crash the second.
    assertOta("rel-b", coordinator.prepareLaunch())
    assertOta("rel-b", launch().second)

    assertOta("rel-a", launch().second)
    assertPointers(active = "rel-a", pending = null, previous = null)
  }

  @Test
  fun anEarlierInstance_cannotConfirmTheReleaseOfALaterOne() {
    confirm("rel-a")
    val (coordinator, _) = launch()
    val earlier = coordinator.launchCount
    stage("rel-b")
    coordinator.prepareLaunch()

    assertFalse(coordinator.notifyAppReady(earlier))
    assertEquals(BootStatus.PENDING, watchdog().currentStatus())
    assertEquals("rel-a", watchdog().currentState().confirmedSlot)
    assertTrue(coordinator.notifyAppReady(coordinator.launchCount))
    assertEquals("rel-b", watchdog().currentState().confirmedSlot)
  }

  @Test
  fun reload_isGrantedOnlyWhenItWouldRunSomethingElse() {
    val (coordinator, _) = launch()
    assertFalse(coordinator.requestReload(coordinator.launchCount))
    stage("rel-a")
    assertFalse(coordinator.requestReload(coordinator.launchCount - 1))
    assertTrue(coordinator.requestReload(coordinator.launchCount))
    // A launch that could not promote it would leave it staged: asking again would loop.
    assertFalse(coordinator.requestReload(coordinator.launchCount))
    coordinator.prepareLaunch()
    assertFalse(coordinator.requestReload(coordinator.launchCount))
    coordinator.rollbackToEmbedded()
    assertTrue(coordinator.requestReload(coordinator.launchCount))
  }

  @Test
  fun noReload_beforeTheHostAskedForABundle() {
    stage("rel-a")
    assertFalse(BootCoordinator(store(), watchdog()).requestReload(0))
  }

  // A start nobody can see opens no boot attempt.

  @Test
  fun backgroundStart_loadsTheStagedBundleAndRecordsNothing() {
    confirm("rel-a")
    stage("rel-b")
    val before = watchdog().currentState()

    assertOta("rel-b", launch(background = true).second)

    assertPointers(active = "rel-b", pending = null, previous = "rel-a")
    assertEquals(before, watchdog().currentState())
  }

  @Test
  fun backgroundStart_ofTheEmbeddedBundleChangesNothing() {
    val (coordinator, result) = launch(background = true)
    assertEmbedded(result)
    coordinator.becameVisible()
    assertEquals(0, watchdog().currentState().bootAttempt)
  }

  @Test
  fun backgroundStarts_addNoFailureAndLeaveNoAttemptOpen() {
    confirm("rel-a")
    stage("rel-b")

    repeat(5) { assertOta("rel-b", launch(background = true).second) }

    assertEquals(BootStatus.CONFIRMED, watchdog().currentStatus())
    assertEquals(0, watchdog().currentState().consecutiveFailures)
  }

  @Test
  fun anUnconfirmedVisibleStart_countsOnceHoweverManyBackgroundStartsFollow() {
    confirm("rel-a")
    stage("rel-b")
    launch()
    repeat(3) { launch(background = true) }
    assertEquals(0, watchdog().currentState().consecutiveFailures)

    launch()

    assertEquals(1, watchdog().currentState().consecutiveFailures)
  }

  @Test
  fun releaseThatKeepsFailingVisibly_rollsBackWithBackgroundStartsInBetween() {
    confirm("rel-a")
    stage("rel-b")
    launch()
    launch(background = true)
    launch()
    launch(background = true)

    assertOta("rel-a", launch().second)

    assertPointers(active = "rel-a", pending = null, previous = null)
  }

  @Test
  fun backgroundStart_makesARetreatThatIsDue() {
    makeRollbackDue()

    assertOta("rel-a", launch(background = true).second)

    assertPointers(active = "rel-a", pending = null, previous = null)
  }

  @Test
  fun backgroundStart_thatComesOnScreenIsCountedOnceFromThen() {
    confirm("rel-a")
    stage("rel-b")
    val attempts = watchdog().currentState().bootAttempt
    val (coordinator, _) = launch(background = true)

    coordinator.becameVisible()
    coordinator.becameVisible()

    val state = watchdog().currentState()
    assertEquals(attempts + 1, state.bootAttempt)
    assertEquals(BootStatus.PENDING, state.status)
    assertEquals("rel-b", state.bootSlot)
  }

  @Test
  fun backgroundStart_thatComesOnScreenAndDiesIsRolledBack() {
    confirm("rel-a")
    stage("rel-b")
    launch(background = true).first.becameVisible()
    launch()

    assertOta("rel-a", launch().second)
  }

  @Test
  fun readyInTheBackground_confirmsOnlyOnceTheAppIsSeen() {
    confirm("rel-a")
    stage("rel-b")
    val (coordinator, _) = launch(background = true)

    assertFalse(coordinator.notifyAppReady())
    assertEquals("rel-a", watchdog().currentState().confirmedSlot)
    coordinator.becameVisible()

    assertEquals(BootStatus.CONFIRMED, watchdog().currentStatus())
    assertEquals("rel-b", watchdog().currentState().confirmedSlot)
  }

  @Test
  fun backgroundStart_seenBeforeItIsReadyConfirmsAsUsual() {
    stage("rel-a")
    val (coordinator, _) = launch(background = true)
    coordinator.becameVisible()
    assertEquals(BootStatus.PENDING, watchdog().currentStatus())

    assertTrue(coordinator.notifyAppReady())

    assertEquals(BootStatus.CONFIRMED, watchdog().currentStatus())
  }

  @Test
  fun readyInTheBackground_doesNotClearARetreatThatBecomesDue() {
    confirm("rel-a")
    stage("rel-b")
    launch()
    launch()
    val (coordinator, _) = launch(background = true)
    assertFalse(coordinator.notifyAppReady())

    // Seeing it counts the second failed start, which decides the retreat.
    coordinator.becameVisible()

    assertEquals(BootStatus.ROLLBACK_REQUIRED, watchdog().currentStatus())
  }

  @Test
  fun becameVisible_doesNothingForACountedLaunch() {
    stage("rel-a")
    val (coordinator, _) = launch()
    val state = watchdog().currentState()

    coordinator.becameVisible()

    assertEquals(state, watchdog().currentState())
  }

  @Test
  fun becameVisible_thatCannotReadTheHistoryIsTriedAgain() {
    stage("rel-a")
    val io = UnreadableBoot(broken = false)
    val (coordinator, _) = launch(watchdogIo = io, background = true)

    io.broken = true
    coordinator.becameVisible()
    assertEquals(0, watchdog().currentState().bootAttempt)
    io.broken = false
    coordinator.becameVisible()

    assertEquals(1, watchdog().currentState().bootAttempt)
  }

  @Test
  fun becameVisible_afterARetreatRecordsNothing() {
    confirm("rel-a")
    val (coordinator, _) = launch(background = true)
    coordinator.rollbackToEmbedded()
    val state = watchdog().currentState()

    coordinator.becameVisible()

    assertEquals(state, watchdog().currentState())
  }

  @Test
  fun aQuestionThatFails_countsTheStart() {
    stage("rel-a")
    val coordinator = BootCoordinator(store(), watchdog())

    assertOta("rel-a", coordinator.prepareLaunch { error("no answer") })

    assertEquals(BootStatus.PENDING, watchdog().currentStatus())
  }

  @Test
  fun theAppComingOnScreenWhileTheQuestionIsAsked_isNotMissed() {
    stage("rel-a")
    val coordinator = BootCoordinator(store(), watchdog())
    var onScreen: Thread? = null

    coordinator.prepareLaunch {
      // It has to wait for the launch: asked outside the lock it would find nothing to open.
      onScreen = thread { coordinator.becameVisible() }.also { it.join(200) }
      true
    }
    onScreen?.join()

    assertEquals(1, watchdog().currentState().bootAttempt)
  }

  private fun makeRollbackDue() {
    confirm("rel-a")
    stage("rel-b")
    launch()
    launch()
    watchdog().beginBoot("rel-b")
    assertTrue(watchdog().requiresRollback())
  }

  private fun store(
    io: FileIo = FileIo.DEFAULT,
    version: String = "1.0.0",
  ): BundleStore =
    BundleStore(
      BundleStoreConfig(otaDirectory = otaDir, installedBinaryVersion = version, fileIo = io),
    )

  private fun watchdog(io: FileIo = FileIo.DEFAULT): BootWatchdog =
    BootWatchdog(BootWatchdogConfig(otaDirectory = otaDir, fileIo = io))

  private fun launch(
    version: String = "1.0.0",
    storeIo: FileIo = FileIo.DEFAULT,
    watchdogIo: FileIo = FileIo.DEFAULT,
    background: Boolean = false,
  ): Pair<BootCoordinator, BundleResolution> {
    val coordinator = BootCoordinator(store(storeIo, version), watchdog(watchdogIo))
    return coordinator to coordinator.prepareLaunch { background }
  }

  /** Commits a slot and marks it pending, as the Update Manager will. */
  private fun stage(slotId: String) {
    val store = store()
    store.createSlot(slotId)
    store.bundlePath(slotId).writeText("// $slotId")
    store.setPendingSlotAfterLoad(slotId)
  }

  private fun BundleStore.setPendingSlotAfterLoad(slotId: String) {
    loadState()
    setPendingSlot(slotId)
  }

  private fun confirm(slotId: String) {
    stage(slotId)
    assertTrue(launch().first.notifyAppReady())
  }

  private fun assertOta(
    slotId: String,
    result: BundleResolution,
  ) {
    assertEquals(BundleSource.OTA, result.source)
    assertEquals(slotId, result.slotId)
  }

  private fun assertEmbedded(result: BundleResolution) {
    assertEquals(BundleSource.EMBEDDED, result.source)
  }

  private fun assertPointers(
    active: String?,
    pending: String?,
    previous: String?,
  ) {
    val state = store().peekState()
    assertEquals(active, state.activeSlot)
    assertEquals(pending, state.pendingSlot)
    assertEquals(previous, state.previousSlot)
  }
}
