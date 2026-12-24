package com.rnota.boot

import com.rnota.resolver.BundleResolution
import com.rnota.resolver.BundleResolver
import com.rnota.resolver.ResolutionReason
import com.rnota.rollback.RollbackEngine
import com.rnota.store.BundleState
import com.rnota.store.BundleStore
import com.rnota.watchdog.BootStateUnreadableException
import com.rnota.watchdog.BootWatchdog
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/**
 * Runs one launch: decides the bundle and keeps the Store, Watchdog and Rollback Engine in step.
 *
 * The host calls [prepareLaunch] once for every JavaScript instance it starts, before loading
 * the bundle, and sends that instance's `notifyAppReady` to the same coordinator.
 */
class BootCoordinator(
  private val store: BundleStore,
  private val watchdog: BootWatchdog,
) {
  private val lock = ReentrantLock()
  private val resolver = BundleResolver(store)
  private val rollback = RollbackEngine(store, watchdog)

  /** OTA slot handed to the host by the latest [prepareLaunch]; null for the embedded bundle. */
  private var launchedSlot: String? = null

  /**
   * Returns the bundle to load. Never throws: if a step that protects the app cannot be
   * completed, the result is the embedded bundle.
   */
  fun prepareLaunch(): BundleResolution =
    lock.withLock {
      launchedSlot = null
      try {
        // Recovery drops dangling references. Every later step re-reads the disk, so a failed
        // recovery write is not fatal.
        ignoringFailure { store.loadState() }
        // Nothing is changed or launched while the boot history cannot be read.
        watchdog.currentState()
        invalidateAfterBinaryUpdate()
        rollback.rollbackIfNeeded()
        // A failed promotion leaves the current slot active and the update still staged.
        ignoringFailure { promotePending() }
        launch()
      } catch (_: Exception) {
        embedded()
      } catch (_: LinkageError) {
        // A class or method this Android version does not have. Other errors still propagate.
        embedded()
      }
    }

  /**
   * Confirms that the bundle from the latest [prepareLaunch] started successfully.
   *
   * Returns false, and writes nothing, for an embedded launch or when the slot is no longer
   * the one being watched. Throws if the confirmation cannot be persisted.
   */
  fun notifyAppReady(): Boolean =
    lock.withLock {
      val slot = launchedSlot ?: return false
      if (watchdog.currentState().bootSlot != slot) {
        return false
      }
      watchdog.markBootSuccessful()
      true
    }

  /** A bundle built for the previous store binary must not run on this one. */
  private fun invalidateAfterBinaryUpdate() {
    // Also the gate for the whole launch: an unreadable state throws before boot.json changes.
    val state = store.readStateStrict()
    val current = store.installedBinaryVersion ?: return
    val written = state.installedBinaryVersion ?: return
    if (written == current) {
      return
    }
    // Watchdog first: if the process dies in between, the version still differs next launch.
    watchdog.reset(forgetConfirmed = true)
    // A new binary starts clean: no slots, no sequence mark, no rejected releases.
    store.saveState(BundleState(installedBinaryVersion = current))
  }

  private fun promotePending() {
    val state = store.readStateStrict()
    val pending = state.pendingSlot ?: return
    if (pending == state.activeSlot) {
      store.saveState(state.copy(pendingSlot = null))
      return
    }
    if (!store.hasCommittedBundle(pending)) {
      return
    }
    // Only a confirmed slot may become the rollback target. If the active one never
    // confirmed, keep the last known good slot instead.
    val previous =
      when (state.activeSlot) {
        null -> null
        watchdog.currentState().confirmedSlot -> state.activeSlot
        else -> state.previousSlot
      }
    store.saveState(
      state.copy(
        activeSlot = pending,
        pendingSlot = null,
        previousSlot = previous.takeIf { it != pending },
      ),
    )
  }

  private fun launch(): BundleResolution {
    var resolution = resolver.resolve()
    var slot = resolution.slotId ?: return resolution

    val attempt =
      try {
        watchdog.beginBoot(slot)
      } catch (e: BootStateUnreadableException) {
        throw e
      } catch (_: Exception) {
        // An unrecorded crash loop can never be detected, so only a proven slot may run.
        if (watchdog.currentState().confirmedSlot != slot) {
          return embedded()
        }
        launchedSlot = slot
        return resolution
      }

    if (attempt.requiresRollback) {
      rollback.rollbackIfNeeded()
      resolution = resolver.resolve()
      slot = resolution.slotId ?: return resolution
      if (watchdog.beginBoot(slot).requiresRollback) {
        return embedded()
      }
    }

    launchedSlot = slot
    return resolution
  }

  private fun embedded(): BundleResolution = BundleResolution.embedded(ResolutionReason.EMBEDDED)

  /** An unreadable boot history is never ignored: it decides what may run. */
  private inline fun ignoringFailure(block: () -> Unit) {
    try {
      block()
    } catch (e: BootStateUnreadableException) {
      throw e
    } catch (_: Exception) {
      // Intentionally ignored; see the call sites.
    }
  }
}
