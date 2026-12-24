package com.rnota.rollback

import com.rnota.store.AtomicWriteCrashPoint
import com.rnota.store.BundleState
import com.rnota.store.BundleStore
import com.rnota.store.BundleStoreConfig
import com.rnota.store.BundleStoreException
import com.rnota.store.ControllableFileIo
import com.rnota.store.FileIo
import com.rnota.store.SimulatedCrashException
import com.rnota.watchdog.BootStatus
import com.rnota.watchdog.BootWatchdog
import com.rnota.watchdog.BootWatchdogConfig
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

/** Partial persistence failures. Mirrored by `RollbackRetryTests.swift`. */
class RollbackRetryTest {
  @get:Rule
  val tmp = TemporaryFolder()

  private lateinit var otaDir: File

  @Before
  fun setUp() {
    otaDir = tmp.newFolder("ota")
    val store = store()
    commit(store, "prev-ok")
    commit(store, "bad-active")
    store.saveState(BundleState(activeSlot = "bad-active", previousSlot = "prev-ok"))
    val watchdog = watchdog()
    repeat(3) { watchdog.beginBoot() }
    assertTrue(watchdog.requiresRollback())
  }

  @Test
  fun markerWriteFailure_changesNothing() {
    val engine = RollbackEngine(store(), watchdog(FailingWrites(allowed = 0)))
    assertThrows(BundleStoreException.DiskFull::class.java) { engine.rollbackIfNeeded() }
    assertEquals("bad-active", store().peekState().activeSlot)
    assertEquals("prev-ok", store().peekState().previousSlot)
    assertRetryRestoresPrevious()
  }

  @Test
  fun storeWriteFailure_keepsStateAndRetrySucceeds() {
    val io = ControllableFileIo()
    val engine = RollbackEngine(store(io), watchdog())
    io.failWriteWithDiskFull = true
    assertThrows(BundleStoreException.DiskFull::class.java) { engine.rollbackIfNeeded() }
    assertEquals("bad-active", store().peekState().activeSlot)
    assertTrue(watchdog().requiresRollback())
    assertRetryRestoresPrevious()
  }

  @Test
  fun crashAfterStateRename_retryKeepsRestoredSlot() {
    val io = ControllableFileIo()
    val engine = RollbackEngine(store(io), watchdog())
    io.crashPoint = AtomicWriteCrashPoint.AFTER_RENAME
    assertThrows(SimulatedCrashException::class.java) { engine.rollbackIfNeeded() }
    assertRetryOnlyAcknowledges("prev-ok")
  }

  @Test
  fun watchdogResetFailure_retryKeepsRestoredSlot() {
    // First write records the target; the second one is the reset.
    val engine = RollbackEngine(store(), watchdog(FailingWrites(allowed = 1)))
    assertThrows(BundleStoreException.DiskFull::class.java) { engine.rollbackIfNeeded() }
    assertEquals("prev-ok", store().peekState().activeSlot)
    assertNull(store().peekState().previousSlot)
    assertTrue(watchdog().requiresRollback())
    assertRetryOnlyAcknowledges("prev-ok")
  }

  @Test
  fun watchdogResetFailure_retrySurvivesAnotherBoot() {
    val engine = RollbackEngine(store(), watchdog(FailingWrites(allowed = 1)))
    assertThrows(BundleStoreException.DiskFull::class.java) { engine.rollbackIfNeeded() }
    watchdog().beginBoot()
    assertRetryOnlyAcknowledges("prev-ok")
  }

  @Test
  fun watchdogResetFailure_explicitRollbackToPreviousRetryDoesNotDemote() {
    val engine = RollbackEngine(store(), watchdog(FailingWrites(allowed = 1)))
    assertThrows(BundleStoreException.DiskFull::class.java) { engine.rollbackToPrevious() }
    val retry = RollbackEngine(store(), watchdog()).rollbackToPrevious()
    assertFalse(retry.performed)
    assertEquals("prev-ok", store().peekState().activeSlot)
    assertNull(watchdog().currentState().rollbackTarget)
  }

  @Test
  fun markBootSuccessful_dropsUnacknowledgedTarget() {
    val engine = RollbackEngine(store(), watchdog(FailingWrites(allowed = 1)))
    assertThrows(BundleStoreException.DiskFull::class.java) { engine.rollbackIfNeeded() }
    watchdog().markBootSuccessful()
    assertNull(watchdog().currentState().rollbackTarget)
    assertEquals(BootStatus.CONFIRMED, watchdog().currentStatus())
  }

  @Test
  fun unacknowledgedTarget_doesNotShieldALaterUpdate() {
    val engine = RollbackEngine(store(), watchdog(FailingWrites(allowed = 1)))
    assertThrows(BundleStoreException.DiskFull::class.java) { engine.rollbackIfNeeded() }
    val store = store()
    commit(store, "next-bad")
    store.saveState(BundleState(activeSlot = "next-bad", previousSlot = "prev-ok"))

    val result = RollbackEngine(store(), watchdog()).rollbackIfNeeded()

    assertTrue(result.performed)
    assertEquals("prev-ok", store().peekState().activeSlot)
  }

  private fun assertRetryRestoresPrevious() {
    val result = RollbackEngine(store(), watchdog()).rollbackIfNeeded()
    assertTrue(result.performed)
    assertEquals("prev-ok", store().peekState().activeSlot)
    assertFalse(watchdog().requiresRollback())
  }

  /** Relaunch: fresh objects read everything from disk. */
  private fun assertRetryOnlyAcknowledges(restored: String) {
    val engine = RollbackEngine(store(), watchdog())
    assertEquals(RollbackDecision.NO_ACTION, engine.currentRollbackDecision())
    val result = engine.rollbackIfNeeded()
    assertFalse(result.performed)
    assertEquals(RollbackReason.ALREADY_AT_TARGET, result.reason)
    assertEquals(restored, store().peekState().activeSlot)
    assertFalse(watchdog().requiresRollback())
    assertNull(watchdog().currentState().rollbackTarget)
    assertEquals(restored, store().also { it.initialize() }.currentState().activeSlot)
  }

  private fun store(io: FileIo = FileIo.DEFAULT) = BundleStore(BundleStoreConfig(otaDirectory = otaDir, fileIo = io))

  private fun watchdog(io: FileIo = FileIo.DEFAULT) =
    BootWatchdog(BootWatchdogConfig(otaDirectory = otaDir, maxFailedAttempts = 2, fileIo = io))

  private fun commit(
    store: BundleStore,
    id: String,
  ) {
    store.createSlot(id).bundleFile.writeBytes(byteArrayOf(0x01))
  }

  /** Lets [allowed] atomic writes through, then reports a full disk. */
  private class FailingWrites(private var allowed: Int) : FileIo by FileIo.DEFAULT {
    override fun writeAtomic(
      target: File,
      temporary: File,
      bytes: ByteArray,
    ) {
      if (allowed-- <= 0) {
        throw BundleStoreException.DiskFull()
      }
      FileIo.DEFAULT.writeAtomic(target, temporary, bytes)
    }
  }
}
