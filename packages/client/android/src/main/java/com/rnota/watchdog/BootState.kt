package com.rnota.watchdog

/**
 * In-memory / on-disk representation of `boot.json` (schema v1).
 *
 * Owned exclusively by [BootWatchdog]. Never written by Bundle Store recovery
 * beyond creating an empty placeholder file.
 */
internal data class BootState(
  val schemaVersion: Int = BootPaths.SUPPORTED_SCHEMA_VERSION,
  val bootAttempt: Int = 0,
  val lastSuccessfulBoot: Int = 0,
  val status: BootStatus = BootStatus.IDLE,
  val consecutiveFailures: Int = 0,
  val lastFailureReason: BootFailureReason = BootFailureReason.NONE,
  /**
   * Target of a rollback that has been started but not acknowledged by [BootWatchdog.reset].
   * Slot id, or "" for the embedded bundle; null when no rollback is in flight.
   */
  val rollbackTarget: String? = null,
  /** Slot the attempt and failure counters belong to; null when unknown. */
  val bootSlot: String? = null,
  /** Last slot that confirmed a successful boot under this binary. */
  val confirmedSlot: String? = null,
) {
  companion object {
    val EMPTY: BootState = BootState()
  }
}
