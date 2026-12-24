package com.rnota.store

/**
 * In-memory representation of `state.json` (schema v2).
 * The store owns all mutations; other modules only receive snapshots.
 */
internal data class BundleState(
  val schemaVersion: Int = OtaPaths.SUPPORTED_SCHEMA_VERSION,
  val installedBinaryVersion: String? = null,
  val activeSlot: String? = null,
  val pendingSlot: String? = null,
  val previousSlot: String? = null,
  /** Highest sequence ever staged under this binary; nothing at or below it is staged again. */
  val highestStagedSequence: Long? = null,
  /** Manifest payload SHA-256 of releases the watchdog rolled back; oldest first. */
  val rejectedReleases: List<String> = emptyList(),
  /** Slot id to manifest payload SHA-256, recorded when the slot was staged. */
  val slotReleases: Map<String, String> = emptyMap(),
) {
  fun referencedSlotIds(): Set<String> =
    buildSet {
      activeSlot?.let { add(it) }
      pendingSlot?.let { add(it) }
      previousSlot?.let { add(it) }
    }

  companion object {
    val EMPTY: BundleState = BundleState()
  }
}
