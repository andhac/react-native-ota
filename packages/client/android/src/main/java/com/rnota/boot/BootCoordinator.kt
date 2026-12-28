package com.rnota.boot

import com.rnota.downloader.DownloadCancellation
import com.rnota.resolver.BundleResolution
import com.rnota.resolver.BundleResolver
import com.rnota.resolver.ResolutionReason
import com.rnota.rollback.RollbackEngine
import com.rnota.rollback.RollbackResult
import com.rnota.store.BundleState
import com.rnota.store.BundleStore
import com.rnota.watchdog.BootStateUnreadableException
import com.rnota.watchdog.BootWatchdog
import java.io.File
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/**
 * Runs one launch: decides the bundle and keeps the Store, Watchdog and Rollback Engine in step.
 *
 * The host calls [prepareLaunch] once for every JavaScript instance it starts, before loading
 * the bundle, and sends that instance's `notifyAppReady` to the same coordinator, with the
 * [launchCount] it read while running, so that an earlier instance cannot confirm a later one.
 *
 * Every change to the slot pointers happens under this object's lock: launches, retreats and the
 * installer's staging step, so that none of them can overwrite another. Keep one per process.
 * Lock order: install lock, this lock, then the store's and the watchdog's; never the reverse.
 */
internal class BootCoordinator(
  internal val store: BundleStore,
  private val watchdog: BootWatchdog,
) {
  private val lock = ReentrantLock()
  private val resolver = BundleResolver(store)
  private val rollback = RollbackEngine(store, watchdog)

  /** OTA slot handed to the host by the latest [prepareLaunch]; null for the embedded bundle. */
  private var launchedSlot: String? = null

  /** Every slot handed to the host in this process. An earlier instance may still be reading one. */
  private val launchedSlots = mutableSetOf<String>()

  /** The OTA slot this process is running, or null for the embedded bundle. */
  internal val launchedSlotId: String?
    get() = lock.withLock { launchedSlot }

  private var launches = 0

  /**
   * False for a launch that began in the background and has not been seen: no boot attempt is open
   * for it, so the release is not blamed for how it ends. See [becameVisible].
   */
  private var launchCounted = true

  /** JavaScript said it was ready while the launch was still uncounted. */
  private var readyWhileUncounted = false

  /** Grows with every [prepareLaunch]: it tells one JavaScript instance from the next. */
  internal val launchCount: Int
    get() = lock.withLock { launches }

  /** Staged slots a reload has been granted for. */
  private val reloadedFor = mutableSetOf<String>()

  /** Cancels the install that is running, if any. */
  private var installCancellation: DownloadCancellation? = null

  /** Shared by every installer over this coordinator. */
  internal val installGate = InstallGate()

  /** Test seam: runs between reading the state for a promotion and saving it. */
  internal var beforePromotionSave: (() -> Unit)? = null

  /**
   * Returns the bundle to load. Never throws: if a step that protects the app cannot be
   * completed, the result is the embedded bundle.
   *
   * [isBackground] answers true only when nobody can see the app: a start by a service, a
   * broadcast or a job. Such a start loads the same bundle and opens no boot attempt, so that a
   * release is not rolled back for a start the user never saw; [becameVisible] opens it. It is
   * asked under the lock, so that the app cannot come on screen unnoticed in between. No answer
   * means the start is counted: an uncounted crash loop is never detected.
   */
  fun prepareLaunch(isBackground: () -> Boolean = { false }): BundleResolution =
    lock.withLock {
      launches++
      launchedSlot = null
      launchCounted = true
      readyWhileUncounted = false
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
        if (runCatching(isBackground).getOrDefault(false)) launchUncounted() else launch()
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
   * Returns false, and writes nothing, for an embedded launch, when the slot is no longer
   * the one being watched, or when [launch] is not the latest one. Throws if the confirmation
   * cannot be persisted.
   *
   * Also false while the launch is uncounted. It is then confirmed by [becameVisible].
   */
  fun notifyAppReady(launch: Int? = null): Boolean =
    lock.withLock {
      if (launch != null && launch != launches) return false
      val slot = launchedSlot ?: return false
      if (!launchCounted) {
        readyWhileUncounted = true
        return false
      }
      if (watchdog.currentState().bootSlot != slot) {
        return false
      }
      watchdog.markBootSuccessful()
      true
    }

  /**
   * The app is on screen. Opens the boot attempt that a background launch left out, so that a
   * release which fails once seen is counted from here; if JavaScript already said it was ready,
   * that is confirmed at once, unless a retreat has just become due. Does nothing for a launch
   * that was counted from the start. Never throws: when the boot history cannot be read or
   * written, the attempt stays open to be made at the next visible moment.
   */
  fun becameVisible() {
    lock.withLock {
      if (launchCounted) return
      val slot = launchedSlot ?: return
      try {
        // After a retreat this process still runs the old release, which is no longer on trial.
        if (store.readStateStrict().activeSlot == slot) {
          val attempt = watchdog.beginBoot(slot)
          if (readyWhileUncounted && !attempt.requiresRollback) {
            watchdog.markBootSuccessful()
          }
        }
        launchCounted = true
      } catch (_: Exception) {
        // Tried again at the next visible moment.
      }
    }
  }

  /**
   * Whether the instance of [launch] should load JavaScript again: true when the next
   * [prepareLaunch] is to run something else, a staged release or the outcome of a retreat.
   * A staged slot is granted once, so that a launch which cannot promote it cannot loop.
   * Throws if the state cannot be read.
   */
  fun requestReload(launch: Int): Boolean =
    lock.withLock {
      // No launch yet means the host never asked for a bundle, so a reload would not either.
      if (launch == 0 || launch != launches) return false
      val state = store.readStateStrict()
      val pending = state.pendingSlot
      if ((pending ?: state.activeSlot) == launchedSlot) return false
      pending == null || reloadedFor.add(pending)
    }

  /**
   * Returns to the embedded bundle and cancels a running install, so that it cannot stage a
   * release afterwards. Does not wait for the install. Throws if the change cannot be saved.
   */
  fun rollbackToEmbedded(): RollbackResult =
    lock.withLock {
      installCancellation?.cancel()
      rollback.rollbackToEmbedded()
    }

  /** As [rollbackToEmbedded], but to the previous slot when there is a usable one. */
  fun rollbackToPrevious(): RollbackResult =
    lock.withLock {
      installCancellation?.cancel()
      rollback.rollbackToPrevious()
    }

  internal fun registerInstall(cancellation: DownloadCancellation) =
    lock.withLock { installCancellation = cancellation }

  internal fun unregisterInstall(cancellation: DownloadCancellation) =
    lock.withLock {
      if (installCancellation === cancellation) {
        installCancellation = null
      }
    }

  /** What an installer decides from. Throws if the state or boot history cannot be read. */
  internal fun installSnapshot(): InstallSnapshot =
    lock.withLock {
      InstallSnapshot(store.readStateStrict(), launchedSlots.toSet(), watchdog.requiresRollback())
    }

  /** See [BundleStore.detachUnreferencedSlots]; slots launched in this process are kept too. */
  internal fun detachUnusedSlots(into: File): List<File> =
    lock.withLock { store.detachUnreferencedSlots(launchedSlots, into) }

  /**
   * Runs [commit], which stages a release, unless the install was cancelled or a rollback is due.
   * A due rollback clears the pending slot, and that release could then never be staged again.
   */
  internal fun commitInstall(
    cancellation: DownloadCancellation,
    commit: () -> Unit,
  ): CommitRefusal? =
    lock.withLock {
      when {
        cancellation.isCancelled -> CommitRefusal.CANCELLED
        watchdog.requiresRollback() -> CommitRefusal.ROLLBACK_PENDING
        else -> {
          commit()
          null
        }
      }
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
    beforePromotionSave?.invoke()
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
        launched(slot)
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

    launched(slot)
    return resolution
  }

  /**
   * The launch of a background start: the same bundle, and nothing recorded. A retreat that was
   * due has been made already, as launches that were seen decided it.
   */
  private fun launchUncounted(): BundleResolution {
    val resolution = resolver.resolve()
    val slot = resolution.slotId ?: return resolution
    if (watchdog.requiresRollback()) return embedded()
    launched(slot)
    launchCounted = false
    return resolution
  }

  private fun launched(slot: String) {
    launchedSlot = slot
    launchedSlots.add(slot)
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
