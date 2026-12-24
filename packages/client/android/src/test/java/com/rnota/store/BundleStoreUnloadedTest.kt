package com.rnota.store

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.IOException

/**
 * Changes made through a store whose in-memory state is missing or stale.
 * Mirrored by `BundleStoreUnloadedTests.swift`.
 */
class BundleStoreUnloadedTest {
  @get:Rule
  val tmp = TemporaryFolder()

  private lateinit var otaDir: File

  private val onDisk =
    BundleState(
      installedBinaryVersion = "1.0.0",
      activeSlot = "active",
      pendingSlot = "pending",
      previousSlot = "previous",
    )

  @Before
  fun setUp() {
    otaDir = tmp.newFolder("ota")
    val writer = store()
    writer.initialize()
    listOf("active", "pending", "previous", "spare").forEach { commit(writer, it) }
    writer.saveState(onDisk)
  }

  @Test
  fun setPendingSlot_keepsTheOtherPointers() {
    store().setPendingSlot("spare")
    assertEquals(onDisk.copy(pendingSlot = "spare"), persisted())
  }

  @Test
  fun clearPendingSlot_keepsTheOtherPointers() {
    store().clearPendingSlot()
    assertEquals(onDisk.copy(pendingSlot = null), persisted())
  }

  @Test
  fun setActiveSlot_keepsTheOtherPointers() {
    store().setActiveSlot("spare")
    assertEquals(onDisk.copy(activeSlot = "spare"), persisted())
  }

  @Test
  fun setPreviousSlot_keepsTheOtherPointers() {
    store().setPreviousSlot("spare")
    assertEquals(onDisk.copy(previousSlot = "spare"), persisted())
  }

  @Test
  fun deleteSlot_refusesAReferencedSlot() {
    for (slot in listOf("active", "pending", "previous")) {
      assertThrows(BundleStoreException.SlotInUse::class.java) { store().deleteSlot(slot) }
      assertTrue(store().hasCommittedBundle(slot))
    }
  }

  @Test
  fun garbageCollect_deletesOnlyUnreferencedSlots() {
    assertEquals(listOf("spare"), store().garbageCollect())
    assertEquals(onDisk, persisted())
  }

  @Test
  fun staleInstance_doesNotOverwriteANewerState() {
    val stale = store()
    stale.initialize()
    val newer = onDisk.copy(activeSlot = "spare", previousSlot = "active")
    store().saveState(newer)

    stale.setPendingSlot(null)
    assertEquals(newer.copy(pendingSlot = null), persisted())
  }

  @Test
  fun staleInstance_doesNotCollectANewlyReferencedSlot() {
    val stale = store()
    stale.initialize()
    store().saveState(onDisk.copy(activeSlot = "spare"))

    assertEquals(listOf("active"), stale.garbageCollect())
    assertTrue(store().hasCommittedBundle("spare"))
  }

  @Test
  fun unreadableState_failsEveryChangeAndLeavesTheDiskAlone() {
    val before = stateFile().readBytes()
    val unreadable = store(UnreadableState)
    val changes =
      listOf<() -> Unit>(
        { unreadable.initialize() },
        { unreadable.loadState() },
        { unreadable.setPendingSlot("spare") },
        { unreadable.setActiveSlot("spare") },
        { unreadable.setPreviousSlot(null) },
        { unreadable.deleteSlot("spare") },
        { unreadable.garbageCollect() },
      )

    changes.forEach { assertThrows(BundleStoreException.IoFailure::class.java) { it() } }

    assertArrayEquals(before, stateFile().readBytes())
    listOf("active", "pending", "previous", "spare").forEach {
      assertTrue(store().hasCommittedBundle(it))
    }
  }

  internal object UnreadableState : FileIo by FileIo.DEFAULT {
    override fun readBytes(file: File): ByteArray =
      if (file.name == OtaPaths.STATE_FILE_NAME) {
        throw IOException("simulated read failure")
      } else {
        FileIo.DEFAULT.readBytes(file)
      }
  }

  private fun store(io: FileIo = FileIo.DEFAULT): BundleStore =
    BundleStore(
      BundleStoreConfig(otaDirectory = otaDir, installedBinaryVersion = "1.0.0", fileIo = io),
    )

  private fun commit(
    store: BundleStore,
    slotId: String,
  ) {
    store.createSlot(slotId)
    store.bundlePath(slotId).writeText("// $slotId")
  }

  private fun persisted(): BundleState = store().peekState()

  private fun stateFile(): File = File(otaDir, OtaPaths.STATE_FILE_NAME)
}
