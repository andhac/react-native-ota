package com.rnota.watchdog

import com.rnota.store.BundleStoreException
import com.rnota.store.FileIo
import com.rnota.store.OtaStateCodec
import java.io.File
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/**
 * M6 — Boot Watchdog (Android).
 *
 * Owns `boot.json` only. Detects incomplete boots and reports when a rollback
 * is advised. Does **not** mutate Bundle Store pointers or delete slots —
 * the Update Manager performs rollback in a later milestone.
 *
 * All public methods are synchronous and filesystem-only.
 */
internal class BootWatchdog(
  private val config: BootWatchdogConfig,
) {
  private val lock = ReentrantLock()
  private val io: FileIo = config.fileIo
  private val bootFile: File = File(config.otaDirectory, BootPaths.BOOT_FILE_NAME)
  private val bootTempFile: File = File(config.otaDirectory, BootPaths.BOOT_TEMP_FILE_NAME)

  @Volatile
  private var cached: BootState = BootState.EMPTY

  /**
   * Record the start of a launch that will load a bundle.
   *
   * If the previous status was [BootStatus.PENDING], the prior launch never
   * confirmed success → counts as an incomplete boot toward the failure threshold.
   *
   * [slotId] names the slot being launched. Counters recorded for a different slot are
   * discarded, so a new update never inherits the failures of the one it replaces.
   */
  internal fun beginBoot(slotId: String? = null): BootResult =
    lock.withLock {
      val stored = readStateLocked()
      val previous =
        if (slotId != null && stored.bootSlot != null && stored.bootSlot != slotId) {
          stored.copy(
            status = BootStatus.IDLE,
            consecutiveFailures = 0,
            lastFailureReason = BootFailureReason.NONE,
            rollbackTarget = null,
          )
        } else {
          stored
        }
      val counted =
        when (previous.status) {
          BootStatus.PENDING -> {
            val failures = previous.consecutiveFailures + 1
            val rollback = failures >= config.maxFailedAttempts
            previous.copy(
              schemaVersion = config.supportedSchemaVersion,
              bootAttempt = previous.bootAttempt + 1,
              status = if (rollback) BootStatus.ROLLBACK_REQUIRED else BootStatus.PENDING,
              consecutiveFailures = failures,
              lastFailureReason =
                if (rollback) {
                  BootFailureReason.REPEATED_FAILURES
                } else {
                  BootFailureReason.INCOMPLETE_BOOT
                },
            )
          }
          BootStatus.ROLLBACK_REQUIRED -> {
            // Stay in rollback-required until Manager acts + [reset] / success after recovery.
            previous.copy(
              schemaVersion = config.supportedSchemaVersion,
              bootAttempt = previous.bootAttempt + 1,
              lastFailureReason = BootFailureReason.REPEATED_FAILURES,
            )
          }
          BootStatus.IDLE, BootStatus.CONFIRMED -> {
            previous.copy(
              schemaVersion = config.supportedSchemaVersion,
              bootAttempt = previous.bootAttempt + 1,
              status = BootStatus.PENDING,
              // Do not clear consecutiveFailures here — only markBootSuccessful / reset clear them.
              lastFailureReason = BootFailureReason.NONE,
            )
          }
        }
      val bootSlot = OtaStateCodec.sanitizeSlotId(slotId) ?: previous.bootSlot
      // A slot that is being rolled back is no longer proven.
      val discredited =
        counted.status == BootStatus.ROLLBACK_REQUIRED && bootSlot == previous.confirmedSlot
      val next =
        counted.copy(
          bootSlot = bootSlot,
          confirmedSlot = previous.confirmedSlot.takeUnless { discredited },
        )
      writeStateLocked(next)
      cached = next
      toResult(next)
    }

  /** Application finished a healthy boot (future: JS `notifyAppReady`). */
  internal fun markBootSuccessful(): BootResult =
    lock.withLock {
      val previous = readStateLocked()
      val next =
        previous.copy(
          schemaVersion = config.supportedSchemaVersion,
          lastSuccessfulBoot = previous.bootAttempt,
          status = BootStatus.CONFIRMED,
          consecutiveFailures = 0,
          rollbackTarget = null,
          lastFailureReason = BootFailureReason.NONE,
          confirmedSlot = previous.bootSlot ?: previous.confirmedSlot,
        )
      writeStateLocked(next)
      cached = next
      toResult(next)
    }

  fun currentStatus(): BootStatus =
    lock.withLock {
      readStateLocked().status
    }

  fun requiresRollback(): Boolean =
    lock.withLock {
      readStateLocked().status == BootStatus.ROLLBACK_REQUIRED
    }

  /**
   * Durably records where a rollback is about to move the pointers ([targetSlotId] null means
   * embedded). If the process dies or [reset] fails after the pointers moved, the Rollback
   * Engine uses this to finish the same transition instead of choosing a new target.
   * Cleared by [reset] and [markBootSuccessful].
   */
  internal fun beginRollback(targetSlotId: String?) {
    lock.withLock {
      val next =
        readStateLocked().copy(
          schemaVersion = config.supportedSchemaVersion,
          rollbackTarget = targetSlotId.orEmpty(),
        )
      writeStateLocked(next)
      cached = next
    }
  }

  /**
   * Clears counters and any recorded rollback. The confirmed slot is kept unless
   * [forgetConfirmed] is set. Does not touch `state.json` or slots.
   */
  internal fun reset(forgetConfirmed: Boolean = false): BootResult =
    lock.withLock {
      // Read even when nothing is kept: an unreadable file must not be replaced.
      val stored = readStateLocked()
      val confirmed = if (forgetConfirmed) null else stored.confirmedSlot
      val next =
        BootState.EMPTY.copy(
          schemaVersion = config.supportedSchemaVersion,
          confirmedSlot = confirmed,
        )
      writeStateLocked(next)
      cached = next
      toResult(next)
    }

  /**
   * Read-only snapshot (may recover empty in memory for corrupt files without rewriting).
   * Like every call here, throws [BootStateUnreadableException] if the file cannot be read.
   */
  fun currentState(): BootState =
    lock.withLock {
      readStateLocked()
    }

  // region internals

  private fun readStateLocked(): BootState {
    discardIncompleteTemp()
    if (!io.exists(bootFile) || !io.isFile(bootFile)) {
      return BootState.EMPTY
    }
    // A file that cannot be read is not a corrupt one: writing over it would lose the counters.
    val bytes =
      try {
        io.readBytes(bootFile)
      } catch (e: Exception) {
        throw BootStateUnreadableException(e)
      }
    val decoded =
      try {
        BootStateCodec.decode(bytes, config.supportedSchemaVersion)
      } catch (_: Exception) {
        null
      }
    return decoded ?: BootState.EMPTY.copy(lastFailureReason = BootFailureReason.CORRUPT_BOOT_STATE)
  }

  private fun writeStateLocked(state: BootState) {
    if (!io.mkdir(config.otaDirectory)) {
      throw BundleStoreException.IoFailure("Cannot create OTA directory for boot.json")
    }
    val bytes = BootStateCodec.encode(state)
    io.writeAtomic(bootFile, bootTempFile, bytes)
  }

  private fun discardIncompleteTemp() {
    if (io.exists(bootTempFile)) {
      io.deleteRecursively(bootTempFile)
    }
  }

  private fun toResult(state: BootState): BootResult =
    BootResult(
      bootAttempt = state.bootAttempt,
      status = state.status,
      requiresRollback = state.status == BootStatus.ROLLBACK_REQUIRED,
      failureReason = state.lastFailureReason,
      consecutiveFailures = state.consecutiveFailures,
    )

  // endregion
}
