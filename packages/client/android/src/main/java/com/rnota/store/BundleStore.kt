package com.rnota.store

import java.io.File
import java.util.UUID
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/**
 * M2 — Bundle Store.
 *
 * Owns on-disk OTA layout and atomic `state.json` transitions.
 * Deliberately unaware of networking, crypto, and React Native bundle loading.
 *
 * Thread-safe: all public mutations take an internal lock.
 */
internal class BundleStore(
  private val config: BundleStoreConfig,
) {
  private val lock = ReentrantLock()
  private val io: FileIo = config.fileIo

  private val otaDir: File = config.otaDirectory
  private val stateFile: File = File(otaDir, OtaPaths.STATE_FILE_NAME)
  private val stateTempFile: File = File(otaDir, OtaPaths.STATE_TEMP_FILE_NAME)
  private val bootFile: File = File(otaDir, OtaPaths.BOOT_FILE_NAME)
  private val slotsDir: File = File(otaDir, OtaPaths.SLOTS_DIR_NAME)

  @Volatile
  private var cachedState: BundleState = BundleState.EMPTY

  internal val directory: File get() = otaDir

  internal val fileIo: FileIo get() = io

  /** The running binary's version, as configured. */
  val installedBinaryVersion: String?
    get() = config.installedBinaryVersion

  /** Creates `<ota>/`, `slots/`, `boot.json`, and recovers `state.json` into a valid snapshot. */
  internal fun initialize() =
    lock.withLock {
      ensureLayout()
      discardIncompleteTemp()
      cachedState = readAndRecoverLocked()
    }

  /** Reads only `state.json` (plus recovery rewrite if needed). Does not scan `slots/`. */
  internal fun loadState(): BundleState =
    lock.withLock {
      ensureLayout()
      discardIncompleteTemp()
      cachedState = readAndRecoverLocked()
      cachedState
    }

  /** Atomically persists [state] (write temp → fsync → rename). */
  internal fun saveState(state: BundleState) =
    lock.withLock {
      ensureLayout()
      val normalized =
        state.copy(
          schemaVersion = config.supportedSchemaVersion,
          installedBinaryVersion = state.installedBinaryVersion ?: config.installedBinaryVersion,
          activeSlot = OtaStateCodec.sanitizeSlotId(state.activeSlot),
          pendingSlot = OtaStateCodec.sanitizeSlotId(state.pendingSlot),
          previousSlot = OtaStateCodec.sanitizeSlotId(state.previousSlot),
          highestStagedSequence = OtaStateCodec.sanitizeSequence(state.highestStagedSequence),
          rejectedReleases = OtaStateCodec.sanitizeRejected(state.rejectedReleases),
          slotReleases = OtaStateCodec.sanitizeSlotReleases(state.slotReleases),
        )
      writeStateLocked(normalized)
      cachedState = normalized
    }

  /**
   * Creates `slots/<id>/` with `assets/`. Does **not** create `bundle.hbc` / `manifest.json`
   * (those are written by Downloader / Verifier). Never touches `state.json`.
   */
  internal fun createSlot(slotId: String): SlotInfo =
    lock.withLock {
      requireValidSlotId(slotId)
      val dir = slotDirectory(slotId)
      if (io.exists(dir)) {
        throw BundleStoreException.SlotAlreadyExists(slotId)
      }
      val assets = File(dir, OtaPaths.ASSETS_DIR_NAME)
      if (!io.mkdir(dir) || !io.mkdir(assets)) {
        throw BundleStoreException.IoFailure("Failed to create slot directories for $slotId")
      }
      slotInfoLocked(slotId)
    }

  internal fun deleteSlot(slotId: String) =
    lock.withLock {
      requireValidSlotId(slotId)
      if (slotId in reloadLocked().referencedSlotIds()) {
        throw BundleStoreException.SlotInUse(slotId)
      }
      val dir = slotDirectory(slotId)
      if (!io.exists(dir)) {
        throw BundleStoreException.SlotNotFound(slotId)
      }
      if (!io.deleteRecursively(dir)) {
        throw BundleStoreException.IoFailure("Failed to delete slot $slotId")
      }
    }

  fun slotExists(slotId: String): Boolean =
    lock.withLock {
      if (!OtaStateCodec.isValidSlotId(slotId)) {
        return false
      }
      io.isDirectory(slotDirectory(slotId))
    }

  /** Explicit directory scan — call only when listing is required. */
  fun listSlots(): List<SlotInfo> =
    lock.withLock {
      ensureLayout()
      io.listNames(slotsDir)
        .filter { OtaStateCodec.isValidSlotId(it) }
        .sorted()
        .map { slotInfoLocked(it) }
    }

  /**
   * Explicitly marks [slotId] as active. Requires a **committed** slot (`bundle.hbc` present).
   * Pass null to clear (embedded fallback). Does not auto-promote pending.
   */
  internal fun setActiveSlot(slotId: String?) =
    lock.withLock {
      if (slotId != null) {
        requireValidSlotId(slotId)
        requireCommittedSlot(slotId)
      }
      val next = reloadLocked().copy(activeSlot = slotId)
      writeStateLocked(next)
      cachedState = next
    }

  /**
   * Moves the pending pointer alone, checking and recording nothing. Releases are staged with
   * [stagePendingRelease]; outside this module only [clearPendingSlot] is available.
   */
  internal fun setPendingSlot(slotId: String?) =
    lock.withLock {
      if (slotId != null) {
        requireValidSlotId(slotId)
        requireCommittedSlot(slotId)
      }
      val next = reloadLocked().copy(pendingSlot = slotId)
      writeStateLocked(next)
      cachedState = next
    }

  internal fun clearPendingSlot() {
    setPendingSlot(null)
  }

  /**
   * Stages a verified release: the pending pointer, the sequence mark and the release hash go
   * into one atomic write. Refuses a rolled-back release, a [sequence] that is not higher than
   * every one staged before, and the slot that is active or previous.
   *
   * [manifestSha256Hex] is the SHA-256 of the signed manifest payload. A watchdog rollback
   * records it from `state.json`, so it never has to read the slot.
   */
  internal fun stagePendingRelease(
    slotId: String,
    sequence: Long,
    manifestSha256Hex: String,
  ) = lock.withLock {
    requireValidSlotId(slotId)
    if (OtaStateCodec.sanitizeSequence(sequence) == null) {
      throw BundleStoreException.InvalidRelease("Sequence is out of range: $sequence")
    }
    if (!OtaStateCodec.isReleaseHash(manifestSha256Hex)) {
      throw BundleStoreException.InvalidRelease("Manifest hash is not a lowercase SHA-256")
    }
    requireCommittedSlot(slotId)
    val state = reloadLocked()
    if (manifestSha256Hex in state.rejectedReleases) {
      throw BundleStoreException.ReleaseRejected(slotId)
    }
    val highest = state.highestStagedSequence
    if (highest != null && sequence <= highest) {
      throw BundleStoreException.StaleSequence(sequence, highest)
    }
    if (slotId == state.activeSlot || slotId == state.previousSlot) {
      throw BundleStoreException.SlotInUse(slotId)
    }
    // Only a slot that can still run needs its hash; this also drops a replaced pending release.
    val kept = state.slotReleases.filterKeys { it == state.activeSlot || it == state.previousSlot }
    val next =
      state.copy(
        pendingSlot = slotId,
        highestStagedSequence = sequence,
        slotReleases = kept + (slotId to manifestSha256Hex),
      )
    writeStateLocked(next)
    cachedState = next
  }

  internal fun setPreviousSlot(slotId: String?) =
    lock.withLock {
      if (slotId != null) {
        requireValidSlotId(slotId)
        requireCommittedSlot(slotId)
      }
      val next = reloadLocked().copy(previousSlot = slotId)
      writeStateLocked(next)
      cachedState = next
    }

  /**
   * Deletes slot directories not referenced by active / pending / previous.
   * Retention policy: active + previous + at most one pending (ARCHITECTURE.md M2).
   */
  internal fun garbageCollect(): List<String> =
    lock.withLock {
      val keep = reloadLocked().referencedSlotIds()
      val deleted = mutableListOf<String>()
      for (name in io.listNames(slotsDir)) {
        if (!OtaStateCodec.isValidSlotId(name)) {
          // Non-conforming directory names are removed defensively.
          io.deleteRecursively(File(slotsDir, name))
          deleted.add(name)
          continue
        }
        if (name !in keep) {
          io.deleteRecursively(File(slotsDir, name))
          deleted.add(name)
        }
      }
      deleted.sorted()
    }

  /**
   * Moves every slot that no pointer names, and that is not in [keep], into [into]. Only renames,
   * so that the lock is held briefly; the caller deletes the returned directories afterwards.
   */
  internal fun detachUnreferencedSlots(
    keep: Set<String>,
    into: File,
  ): List<File> =
    lock.withLock {
      val referenced = reloadLocked().referencedSlotIds()
      if (!io.mkdir(into)) {
        throw BundleStoreException.IoFailure("Cannot create $into")
      }
      io.listNames(slotsDir)
        .filter { it !in referenced && it !in keep }
        .mapNotNull { name ->
          // A leading dot is not a valid slot id, so this never collides with a slot being built.
          val target = File(into, ".trash-${UUID.randomUUID()}")
          try {
            io.rename(File(slotsDir, name), target)
            target
          } catch (_: Exception) {
            null // Left where it is; the next cleanup tries again.
          }
        }
    }

  /** Path helpers for other modules (Downloader writes into these). */
  fun slotDirectory(slotId: String): File = File(slotsDir, slotId)

  fun bundlePath(slotId: String): File = File(slotDirectory(slotId), OtaPaths.BUNDLE_FILE_NAME)

  fun manifestPath(slotId: String): File = File(slotDirectory(slotId), OtaPaths.MANIFEST_FILE_NAME)

  fun assetsDirectory(slotId: String): File = File(slotDirectory(slotId), OtaPaths.ASSETS_DIR_NAME)

  /**
   * Snapshot of what this instance last loaded or wrote: [BundleState.EMPTY] until then, and
   * stale if another instance has written since. Not for deciding what to change.
   */
  fun currentState(): BundleState = lock.withLock { cachedState }

  /**
   * Read-only snapshot of `state.json` for M1 Bundle Resolver.
   *
   * Does **not** create layout, recover, or write. Missing / corrupt / future-schema
   * payloads yield [BundleState.EMPTY] (no active slot → embedded).
   */
  fun peekState(): BundleState =
    try {
      readStateStrict()
    } catch (_: Exception) {
      BundleState.EMPTY
    }

  /**
   * Like [peekState], but throws when `state.json` exists and cannot be read. For callers that
   * go on to change pointers or boot history, where "unreadable" must not look like "empty".
   */
  internal fun readStateStrict(): BundleState =
    lock.withLock {
      decodeStateFileLocked() ?: BundleState.EMPTY
    }

  /** True when `slots/<id>/bundle.hbc` exists as a regular file. Read-only. */
  fun hasCommittedBundle(slotId: String): Boolean =
    lock.withLock {
      OtaStateCodec.isValidSlotId(slotId) && isCommittedLocked(slotId)
    }

  // region internals

  private fun ensureLayout() {
    if (!io.mkdir(otaDir)) {
      throw BundleStoreException.IoFailure("Cannot create OTA directory: $otaDir")
    }
    if (!io.mkdir(slotsDir)) {
      throw BundleStoreException.IoFailure("Cannot create slots directory: $slotsDir")
    }
    if (!io.exists(bootFile)) {
      // M6 owns boot.json semantics; we only ensure the path exists.
      try {
        io.writeAtomic(bootFile, File(otaDir, "${OtaPaths.BOOT_FILE_NAME}.tmp"), "{}\n".toByteArray())
      } catch (e: BundleStoreException) {
        throw e
      } catch (e: Exception) {
        throw BundleStoreException.IoFailure("Cannot create boot.json", e)
      }
    }
  }

  /**
   * State to base a change on. Read from disk every time: this instance may never have loaded
   * it, and another instance may have written since. Trusting the cache could overwrite live
   * pointers or delete the slots they name.
   */
  private fun reloadLocked(): BundleState {
    ensureLayout()
    cachedState = readAndRecoverLocked()
    return cachedState
  }

  private fun discardIncompleteTemp() {
    if (io.exists(stateTempFile)) {
      io.deleteRecursively(stateTempFile)
    }
  }

  private fun readAndRecoverLocked(): BundleState {
    val loaded = decodeStateFileLocked()

    val base = loaded ?: BundleState.EMPTY.copy(installedBinaryVersion = config.installedBinaryVersion)
    val recovered = sanitizeReferences(base)
    val needsRewrite =
      loaded == null ||
        recovered != base ||
        recovered.schemaVersion != config.supportedSchemaVersion

    val toPersist =
      recovered.copy(
        schemaVersion = config.supportedSchemaVersion,
        installedBinaryVersion = recovered.installedBinaryVersion ?: config.installedBinaryVersion,
      )

    if (needsRewrite) {
      writeStateLocked(toPersist)
    }
    return toPersist
  }

  /** Null when the file is missing or corrupt; throws when it exists but cannot be read. */
  private fun decodeStateFileLocked(): BundleState? {
    if (!io.exists(stateFile) || !io.isFile(stateFile)) {
      return null
    }
    // A file that cannot be read is not a corrupt file: treating it so would lose the pointers.
    val bytes =
      try {
        io.readBytes(stateFile)
      } catch (e: Exception) {
        throw BundleStoreException.IoFailure("Cannot read state.json", e)
      }
    return try {
      OtaStateCodec.decode(bytes, config.supportedSchemaVersion)
    } catch (_: Exception) {
      null
    }
  }

  private fun sanitizeReferences(state: BundleState): BundleState {
    fun resolve(id: String?): String? {
      if (id == null) return null
      val sanitized = OtaStateCodec.sanitizeSlotId(id) ?: return null
      return if (isCommittedLocked(sanitized)) sanitized else null
    }
    return state.copy(
      activeSlot = resolve(state.activeSlot),
      pendingSlot = resolve(state.pendingSlot),
      previousSlot = resolve(state.previousSlot),
    )
  }

  private fun writeStateLocked(state: BundleState) {
    val bytes = OtaStateCodec.encode(state)
    io.writeAtomic(stateFile, stateTempFile, bytes)
  }

  private fun requireValidSlotId(slotId: String) {
    if (!OtaStateCodec.isValidSlotId(slotId)) {
      throw BundleStoreException.InvalidSlotId(slotId)
    }
  }

  private fun requireCommittedSlot(slotId: String) {
    if (!io.isDirectory(slotDirectory(slotId))) {
      throw BundleStoreException.SlotNotFound(slotId)
    }
    if (!isCommittedLocked(slotId)) {
      throw BundleStoreException.SlotNotCommitted(slotId)
    }
  }

  private fun isCommittedLocked(slotId: String): Boolean = io.isFile(bundlePath(slotId))

  private fun slotInfoLocked(slotId: String): SlotInfo {
    val dir = slotDirectory(slotId)
    return SlotInfo(
      id = slotId,
      directory = dir,
      bundleFile = bundlePath(slotId),
      manifestFile = manifestPath(slotId),
      assetsDirectory = assetsDirectory(slotId),
      isCommitted = isCommittedLocked(slotId),
    )
  }

  // endregion
}
