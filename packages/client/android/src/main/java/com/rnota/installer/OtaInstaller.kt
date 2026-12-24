package com.rnota.installer

import com.rnota.boot.BootCoordinator
import com.rnota.boot.CommitRefusal
import com.rnota.boot.InstallSnapshot
import com.rnota.downloader.DownloadCancellation
import com.rnota.downloader.DownloadConfig
import com.rnota.downloader.DownloadFailureReason
import com.rnota.downloader.DownloadRequest
import com.rnota.downloader.OtaDownloader
import com.rnota.extractor.ArchiveExtractor
import com.rnota.extractor.ExtractionConfig
import com.rnota.extractor.ExtractionResult
import com.rnota.store.BundleStoreException
import com.rnota.store.OtaPaths
import com.rnota.store.OtaStateCodec
import com.rnota.store.syncDirectory
import com.rnota.store.usableBytes
import com.rnota.verifier.BundleVerifier
import com.rnota.verifier.HexUtils
import com.rnota.verifier.ManifestVerification
import com.rnota.verifier.ParsedManifest
import com.rnota.verifier.SafeFiles
import com.rnota.verifier.VerificationFailureReason
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.security.MessageDigest
import kotlin.concurrent.thread
import kotlin.concurrent.withLock

/**
 * M3 — installs one offered release: verify the manifest, download, check the package, unpack,
 * verify the result and stage it for the next launch. See INSTALLER.md.
 *
 * Create one per [BootCoordinator], and call [install] off the main thread.
 */
internal class OtaInstaller internal constructor(
  private val coordinator: BootCoordinator,
  private val config: InstallerConfig,
  private val freeSpace: (File) -> Long?,
  private val tune: (DownloadConfig) -> DownloadConfig,
  background: (() -> Unit) -> Unit,
  private val checkpoint: (InstallStep) -> Unit,
) {
  constructor(coordinator: BootCoordinator, config: InstallerConfig) : this(
    coordinator = coordinator,
    config = config,
    freeSpace = ::usableBytes,
    tune = { it },
    background = { task -> thread(isDaemon = true, name = "rnota-cleanup") { task() } },
    checkpoint = {},
  )

  private val store = coordinator.store
  private val fileIo = store.fileIo
  private val gate = coordinator.installGate
  private val otaDir: File = store.directory
  private val stagingDir = File(otaDir, OtaPaths.STAGING_DIR_NAME)
  private val slotsDir = File(otaDir, OtaPaths.SLOTS_DIR_NAME)
  private val verifier = BundleVerifier()

  /** Null when the configuration is unusable. */
  private val downloader: OtaDownloader? =
    if (config.problem() != null) {
      null
    } else {
      OtaDownloader(
        tune(
          DownloadConfig(
            otaDirectory = otaDir,
            allowInsecureHttp = config.allowInsecureHttp,
            insecureHttpLoopbackOnly = config.insecureHttpLoopbackOnly,
            maxPackageSize = config.maxPackageSize,
            freeSpaceReserve = config.freeSpaceReserve,
            freeSpace = freeSpace,
            fileIo = fileIo,
          ),
        ),
      )
    }

  init {
    background(::cleanUp)
  }

  private class Failure(
    val code: InstallCode,
    val detail: String? = null,
    val httpStatus: Int? = null,
  ) : Exception(code.name)

  /**
   * Blocks until the release is staged or refused. Never throws. [onProgress] is called on the
   * calling thread. [cancellation] has no effect once the release is being staged.
   */
  fun install(
    offer: ReleaseOffer,
    cancellation: DownloadCancellation = DownloadCancellation(),
    onProgress: ((InstallProgress) -> Unit)? = null,
  ): InstallResult {
    if (!gate.installing.compareAndSet(false, true)) {
      return InstallResult(InstallCode.INSTALL_IN_PROGRESS)
    }
    return try {
      // Registered first, so that a retreat also cancels an install that is still waiting.
      coordinator.registerInstall(cancellation)
      gate.files.withLock { run(offer, cancellation, onProgress) }
    } catch (e: Failure) {
      InstallResult(e.code, e.detail, e.httpStatus)
    } catch (e: Exception) {
      InstallResult(codeFor(e), e.message)
    } catch (e: LinkageError) {
      InstallResult(InstallCode.STORAGE_ERROR, e.toString())
    } finally {
      coordinator.unregisterInstall(cancellation)
      gate.installing.set(false)
    }
  }

  /**
   * Removes what an interrupted install left behind. Runs in the background when the installer is
   * created; never part of a launch. Does nothing while an install runs.
   */
  fun cleanUp() {
    if (!gate.files.tryLock()) {
      return
    }
    try {
      fileIo.listNames(stagingDir).forEach { fileIo.deleteRecursively(File(stagingDir, it)) }
      val state = coordinator.installSnapshot().state
      listOfNotNull(state.activeSlot, state.pendingSlot).forEach { downloader?.discard(it) }
    } catch (_: Exception) {
      // The next cleanup tries again.
    } catch (_: LinkageError) {
      // A class or method this Android version does not have. It must not end the thread's process.
    } finally {
      gate.files.unlock()
    }
  }

  private fun run(
    offer: ReleaseOffer,
    cancellation: DownloadCancellation,
    onProgress: ((InstallProgress) -> Unit)?,
  ): InstallResult {
    fun step(at: InstallStep) {
      checkpoint(at)
      if (cancellation.isCancelled) throw Failure(InstallCode.CANCELLED)
    }

    fun report(progress: InstallProgress) {
      // A listener that throws must not fail the install.
      runCatching { onProgress?.invoke(progress) }
    }

    step(InstallStep.STARTED)
    config.problem()?.let { throw Failure(InstallCode.NOT_CONFIGURED, it) }
    val downloader = checkNotNull(downloader)
    val id = offer.id
    if (!OtaStateCodec.isValidSlotId(id)) throw Failure(InstallCode.INVALID_RELEASE, "bad release id")

    val manifestBytes = offer.manifest.toByteArray(Charsets.UTF_8)
    val manifest = verifyManifest(manifestBytes, offer)
    val hash = manifest.payloadSha256Hex
    val extractedSize = manifest.bundleSizeBytes + manifest.assets.sumOf { it.sizeBytes }
    step(InstallStep.VERIFIED)

    refusal(coordinator.installSnapshot(), manifest, hash, extractedSize)?.let { return it }
    step(InstallStep.ACCEPTED)

    removeUnusedSlots()
    runCatching { downloader.prune(keep = setOf(id)) }

    var reported = -1L
    val download =
      downloader.download(
        DownloadRequest(id, offer.packageUrl, manifest.packageSizeBytes, reservedBytes = extractedSize),
        cancellation,
      ) { received, total ->
        if (reported < 0 || received < reported || received - reported >= total / 100 || received == total) {
          if (received != reported) report(InstallProgress(id, InstallPhase.DOWNLOADING, received, total))
          reported = received
        }
      }
    if (cancellation.isCancelled) throw Failure(InstallCode.CANCELLED)
    val archive = download.file ?: throw downloadFailure(id, download.reason, download.httpStatus)
    step(InstallStep.DOWNLOADED)

    report(InstallProgress(id, InstallPhase.VERIFYING))
    checkPackage(id, archive, manifest)
    step(InstallStep.PACKAGE_CHECKED)

    report(InstallProgress(id, InstallPhase.STAGING))
    val work = File(stagingDir, id)
    var staged = false
    try {
      unpack(id, archive, manifest, work, ::step)
      fileIo.writeAtomic(File(work, OtaPaths.MANIFEST_FILE_NAME), File(work, "manifest.tmp"), manifestBytes)
      val signature = File(work, "${OtaPaths.MANIFEST_FILE_NAME}.sig")
      fileIo.writeAtomic(signature, File(work, "signature.tmp"), offer.signature.toByteArray(Charsets.UTF_8))
      // Children before parents.
      work.walkBottomUp().filter { it.isDirectory }.forEach(::syncDirectory)
      syncDirectory(stagingDir)
      step(InstallStep.METADATA_WRITTEN)

      checkSlot(id, work)
      step(InstallStep.SLOT_VERIFIED)

      commit(id, manifest.sequence, hash, work, cancellation)
      staged = true
    } finally {
      if (!staged) {
        fileIo.deleteRecursively(work)
        // The slot may have been renamed into place before staging failed.
        removeUnusedSlots()
      }
    }

    checkpoint(InstallStep.STAGED)
    runCatching { downloader.discard(id) }
    removeUnusedSlots()
    return InstallResult(InstallCode.STAGED)
  }

  private fun verifyManifest(
    bytes: ByteArray,
    offer: ReleaseOffer,
  ): ParsedManifest {
    val result =
      verifier.verifyManifest(bytes, offer.signature, config.trustedPublicKeys, offer.id, config.runtimeVersion)
    return when (result) {
      is ManifestVerification.Verified -> result.manifest
      is ManifestVerification.Rejected -> {
        val code =
          when (result.reason) {
            VerificationFailureReason.SIGNATURE_MISSING,
            VerificationFailureReason.MALFORMED_SIGNATURE,
            VerificationFailureReason.SIGNATURE_INVALID,
            -> InstallCode.SIGNATURE_INVALID
            VerificationFailureReason.RUNTIME_MISMATCH -> InstallCode.INCOMPATIBLE_RUNTIME
            else -> InstallCode.INVALID_RELEASE
          }
        throw Failure(code, result.message ?: result.reason.name)
      }
    }
  }

  /** The answer when there is nothing to download, or null to go ahead. */
  private fun refusal(
    snapshot: InstallSnapshot,
    manifest: ParsedManifest,
    hash: String,
    extractedSize: Long,
  ): InstallResult? {
    val state = snapshot.state
    val id = manifest.releaseId
    // First: the running or waiting release is not stale, although its sequence is not higher.
    if (state.activeSlot != null && state.slotReleases[state.activeSlot] == hash) {
      return InstallResult(InstallCode.ALREADY_ACTIVE)
    }
    if (state.pendingSlot != null && state.slotReleases[state.pendingSlot] == hash) {
      return InstallResult(InstallCode.ALREADY_PENDING)
    }
    val highest = state.highestStagedSequence
    val minimum = config.minimumSequence
    val code =
      when {
        hash in state.rejectedReleases -> InstallCode.ROLLED_BACK_RELEASE
        highest != null && manifest.sequence <= highest -> InstallCode.STALE_RELEASE
        minimum != null && manifest.sequence < minimum -> InstallCode.STALE_RELEASE
        id in state.referencedSlotIds() || id in snapshot.launchedSlots -> InstallCode.RELEASE_IN_USE
        manifest.packageSizeBytes > config.maxPackageSize || extractedSize > config.maxExtractedSize ->
          InstallCode.TOO_LARGE
        // The rollback would clear what gets staged, and it could never be staged again.
        snapshot.rollbackDue -> InstallCode.ROLLBACK_PENDING
        else -> return null
      }
    throw Failure(code)
  }

  private fun downloadFailure(
    id: String,
    reason: DownloadFailureReason,
    httpStatus: Int?,
  ): Failure {
    val code =
      when (reason) {
        DownloadFailureReason.CANCELLED -> InstallCode.CANCELLED
        DownloadFailureReason.INVALID_REQUEST -> InstallCode.INVALID_RELEASE
        DownloadFailureReason.INSECURE_URL -> InstallCode.INSECURE_URL
        DownloadFailureReason.ALREADY_IN_PROGRESS -> InstallCode.INSTALL_IN_PROGRESS
        DownloadFailureReason.NETWORK,
        DownloadFailureReason.HTTP_STATUS,
        DownloadFailureReason.UNEXPECTED_CONTENT_TYPE,
        -> InstallCode.NETWORK
        // The declared size was within the limit, so the server is sending something else.
        DownloadFailureReason.SIZE_MISMATCH,
        DownloadFailureReason.TOO_LARGE,
        -> InstallCode.PACKAGE_MISMATCH
        DownloadFailureReason.DISK_FULL -> InstallCode.INSUFFICIENT_SPACE
        DownloadFailureReason.IO_FAILURE, DownloadFailureReason.NONE -> InstallCode.STORAGE_ERROR
      }
    if (code == InstallCode.PACKAGE_MISMATCH) discard(id)
    return Failure(code, reason.name, httpStatus)
  }

  /** The whole package against the signed size and hash. */
  private fun checkPackage(
    id: String,
    archive: File,
    manifest: ParsedManifest,
  ) {
    if (!SafeFiles.isRegularFile(archive)) throw Failure(InstallCode.STORAGE_ERROR, "package is not a file")
    val digest = MessageDigest.getInstance("SHA-256")
    var size = 0L
    FileInputStream(archive).use { input ->
      val buffer = ByteArray(64 * 1024)
      while (true) {
        val read = input.read(buffer)
        if (read < 0) break
        digest.update(buffer, 0, read)
        size += read
      }
    }
    if (size != manifest.packageSizeBytes || HexUtils.bytesToHex(digest.digest()) != manifest.packageSha256Hex) {
      discard(id)
      throw Failure(InstallCode.PACKAGE_MISMATCH, "package does not match the signed manifest")
    }
  }

  private fun unpack(
    id: String,
    archive: File,
    manifest: ParsedManifest,
    work: File,
    step: (InstallStep) -> Unit,
  ) {
    if (!fileIo.mkdir(stagingDir)) throw Failure(InstallCode.STORAGE_ERROR, "cannot create staging")
    fileIo.deleteRecursively(work)
    step(InstallStep.EXTRACTING)
    val limits = ExtractionConfig(config.maxExtractedSize, config.freeSpaceReserve, freeSpace)
    when (val result = ArchiveExtractor.extract(archive, manifest, work, limits)) {
      ExtractionResult.OK -> step(InstallStep.EXTRACTED)
      ExtractionResult.DISK_FULL -> throw Failure(InstallCode.INSUFFICIENT_SPACE, result.name)
      ExtractionResult.IO_FAILURE,
      ExtractionResult.DESTINATION_EXISTS,
      -> throw Failure(InstallCode.STORAGE_ERROR, result.name)
      ExtractionResult.TOO_LARGE -> throw Failure(InstallCode.TOO_LARGE, result.name)
      else -> {
        // The bytes match the signed hash, so downloading them again cannot help.
        discard(id)
        throw Failure(InstallCode.PACKAGE_INVALID, result.name)
      }
    }
  }

  private fun checkSlot(
    id: String,
    work: File,
  ) {
    val result = verifier.verifySlot(work, config.trustedPublicKeys, otaDir, config.runtimeVersion)
    if (result.isVerified) return
    if (result.reason == VerificationFailureReason.BUNDLE_UNREADABLE ||
      result.reason == VerificationFailureReason.INTERNAL_ERROR
    ) {
      throw Failure(InstallCode.STORAGE_ERROR, result.reason.name)
    }
    discard(id)
    throw Failure(InstallCode.PACKAGE_INVALID, result.reason.name)
  }

  private fun commit(
    id: String,
    sequence: Long,
    hash: String,
    work: File,
    cancellation: DownloadCancellation,
  ) {
    val refused =
      coordinator.commitInstall(cancellation) {
        checkpoint(InstallStep.COMMITTING)
        fileIo.rename(work, File(slotsDir, id))
        syncDirectory(slotsDir)
        syncDirectory(stagingDir)
        checkpoint(InstallStep.RENAMED)
        store.stagePendingRelease(id, sequence, hash)
      }
    when (refused) {
      CommitRefusal.CANCELLED -> throw Failure(InstallCode.CANCELLED)
      CommitRefusal.ROLLBACK_PENDING -> throw Failure(InstallCode.ROLLBACK_PENDING)
      null -> Unit
    }
  }

  /** Renames under the locks, deletes after them: a launch never waits for a delete. */
  private fun removeUnusedSlots() {
    val detached = runCatching { coordinator.detachUnusedSlots(stagingDir) }.getOrDefault(emptyList())
    detached.forEach { runCatching { fileIo.deleteRecursively(it) } }
  }

  private fun discard(id: String) {
    runCatching { downloader?.discard(id) }
  }

  private fun codeFor(e: Exception): InstallCode =
    when (e) {
      is BundleStoreException.DiskFull -> InstallCode.INSUFFICIENT_SPACE
      is BundleStoreException.ReleaseRejected -> InstallCode.ROLLED_BACK_RELEASE
      is BundleStoreException.StaleSequence -> InstallCode.STALE_RELEASE
      is BundleStoreException.SlotInUse -> InstallCode.RELEASE_IN_USE
      is IOException ->
        if (e.message.orEmpty().contains("no space", ignoreCase = true)) {
          InstallCode.INSUFFICIENT_SPACE
        } else {
          InstallCode.STORAGE_ERROR
        }
      else -> InstallCode.STORAGE_ERROR
    }
}
