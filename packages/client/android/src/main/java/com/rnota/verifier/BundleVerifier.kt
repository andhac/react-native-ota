package com.rnota.verifier

import com.rnota.store.OtaPaths
import java.io.File
import java.security.MessageDigest

/**
 * Security gate for OTA bundles — validation only, never activation.
 *
 * Pipeline: path safety → exists → readable → size → SHA-256 → optional Ed25519 manifest
 * signature → optional runtimeVersion → VERIFIED / REJECTED.
 */
internal class BundleVerifier(
  private val chunkSizeBytes: Int = DEFAULT_CHUNK_SIZE_BYTES,
) {
  /**
   * Verifies a single bundle file against expected metadata.
   */
  fun verify(request: VerificationRequest): VerificationResult {
    val expectedHash = HexUtils.normalizeSha256Hex(request.expectedSha256Hex)
    if (expectedHash == null) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.MALFORMED_HASH,
        expectedSha256Hex = request.expectedSha256Hex,
        message = "Expected SHA-256 must be 64 hex characters",
      )
    }

    val bundleFile = PathGuard.resolveUnderRoot(request.bundleFile, request.allowedRoot)
    if (bundleFile == null) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.PATH_UNSAFE,
        expectedSha256Hex = expectedHash,
        message = "Bundle path is outside allowed root",
      )
    }

    if (!bundleFile.exists()) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.BUNDLE_MISSING,
        expectedSha256Hex = expectedHash,
        message = "Bundle file does not exist",
      )
    }

    if (!SafeFiles.isRegularFile(bundleFile)) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.BUNDLE_UNREADABLE,
        expectedSha256Hex = expectedHash,
        message = "Bundle path is not a regular file",
      )
    }

    if (!bundleFile.canRead()) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.BUNDLE_UNREADABLE,
        expectedSha256Hex = expectedHash,
        message = "Bundle file is not readable",
      )
    }

    val sizeBytes = bundleFile.length()
    if (sizeBytes == 0L) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.BUNDLE_EMPTY,
        expectedSha256Hex = expectedHash,
        bundleSizeBytes = 0L,
        message = "Bundle file is empty",
      )
    }

    request.expectedSizeBytes?.let { expectedSize ->
      if (sizeBytes != expectedSize) {
        return VerificationResult.rejected(
          reason = VerificationFailureReason.SIZE_MISMATCH,
          expectedSha256Hex = expectedHash,
          bundleSizeBytes = sizeBytes,
          message = "Expected size $expectedSize bytes, actual $sizeBytes bytes",
        )
      }
    }

    val manifestResult = verifyManifestChain(request, expectedHash, sizeBytes)
    if (manifestResult != null) {
      return manifestResult
    }

    val actualHashBytes = hashFile(bundleFile)
    if (actualHashBytes == null) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.BUNDLE_UNREADABLE,
        expectedSha256Hex = expectedHash,
        bundleSizeBytes = sizeBytes,
        message = "Failed to read bundle for hashing",
      )
    }

    val actualHash = HexUtils.bytesToHex(actualHashBytes)
    if (!constantTimeHashEquals(expectedHash, actualHash)) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.HASH_MISMATCH,
        expectedSha256Hex = expectedHash,
        actualSha256Hex = actualHash,
        bundleSizeBytes = sizeBytes,
        message = "SHA-256 mismatch",
      )
    }

    return VerificationResult.verified(
      expectedSha256Hex = expectedHash,
      actualSha256Hex = actualHash,
      bundleSizeBytes = sizeBytes,
    )
  }

  /**
   * Verifies a manifest and its detached signature before anything is downloaded.
   *
   * [runtimeVersion] is the running binary's, and [expectedReleaseId] the release being installed.
   */
  internal fun verifyManifest(
    manifestBytes: ByteArray,
    signatureBase64: String?,
    trustedPublicKeys: List<ByteArray>,
    expectedReleaseId: String,
    runtimeVersion: String,
  ): ManifestVerification {
    val manifest =
      when (val parsed = ManifestCodec.parse(manifestBytes)) {
        is ManifestParseResult.Ok -> parsed.manifest
        is ManifestParseResult.Err -> return ManifestVerification.Rejected(parsed.reason, parsed.message)
      }

    val encoded = signatureBase64?.trim { it == ' ' || it == '\t' || it == '\r' || it == '\n' }
    if (trustedPublicKeys.isEmpty() || encoded.isNullOrEmpty()) {
      return ManifestVerification.Rejected(VerificationFailureReason.SIGNATURE_MISSING)
    }
    val signature =
      Ed25519Verifier.decodeBase64Signature(encoded)
        ?: return ManifestVerification.Rejected(VerificationFailureReason.MALFORMED_SIGNATURE)
    if (!verifySignatureWithAnyKey(manifest.signingPayloadBytes, signature, trustedPublicKeys)) {
      return ManifestVerification.Rejected(VerificationFailureReason.SIGNATURE_INVALID)
    }

    if (manifest.releaseId != expectedReleaseId) {
      return ManifestVerification.Rejected(VerificationFailureReason.RELEASE_MISMATCH)
    }
    if (manifest.runtimeVersion != runtimeVersion) {
      return ManifestVerification.Rejected(VerificationFailureReason.RUNTIME_MISMATCH)
    }
    return ManifestVerification.Verified(manifest)
  }

  /**
   * Verifies an extracted slot directory: manifest signature, bundle hash, and asset hashes.
   *
   * Does not mutate [state.json] or mark the slot verified — orchestration is M3's job.
   */
  fun verifySlot(
    slotDirectory: File,
    trustedPublicKeys: List<ByteArray>,
    allowedRoot: File,
    runningRuntimeVersion: String? = null,
    signatureBase64: String? = null,
  ): VerificationResult {
    val slot = PathGuard.resolveUnderRoot(slotDirectory, allowedRoot)
    if (slot == null) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.PATH_UNSAFE,
        message = "Slot directory is outside allowed root",
      )
    }

    if (!slot.isDirectory) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.BUNDLE_MISSING,
        message = "Slot directory does not exist",
      )
    }

    val manifestFile =
      PathGuard.resolveUnderRoot(File(slot, OtaPaths.MANIFEST_FILE_NAME), slot)
        ?: return VerificationResult.rejected(
          reason = VerificationFailureReason.PATH_UNSAFE,
          message = "manifest.json escapes the slot",
        )
    val (parsed, parseFailure) = parseManifest(manifestFile)
    if (parseFailure != null) {
      return parseFailure
    }
    val manifest = parsed!!

    if (trustedPublicKeys.isEmpty()) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.SIGNATURE_MISSING,
        expectedSha256Hex = manifest.bundleSha256Hex,
        message = "No trusted public keys configured",
      )
    }

    val signatureFile =
      PathGuard.resolveUnderRoot(File(slot, "${OtaPaths.MANIFEST_FILE_NAME}.sig"), slot)
        ?: return VerificationResult.rejected(
          reason = VerificationFailureReason.PATH_UNSAFE,
          expectedSha256Hex = manifest.bundleSha256Hex,
          message = "Detached signature escapes the slot",
        )
    val sigEncoded = signatureBase64 ?: readSignatureSidecar(signatureFile)
    if (sigEncoded.isNullOrEmpty()) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.SIGNATURE_MISSING,
        expectedSha256Hex = manifest.bundleSha256Hex,
        message = "Detached manifest signature is missing",
      )
    }

    val signatureBytes = Ed25519Verifier.decodeBase64Signature(sigEncoded)
    if (signatureBytes == null) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.MALFORMED_SIGNATURE,
        expectedSha256Hex = manifest.bundleSha256Hex,
        message = "Detached signature is malformed",
      )
    }

    if (!verifySignatureWithAnyKey(manifest.signingPayloadBytes, signatureBytes, trustedPublicKeys)) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.SIGNATURE_INVALID,
        expectedSha256Hex = manifest.bundleSha256Hex,
        message = "Ed25519 signature verification failed",
      )
    }

    runningRuntimeVersion?.let { running ->
      val manifestRuntime = manifest.runtimeVersion
      if (manifestRuntime != running) {
        return VerificationResult.rejected(
          reason = VerificationFailureReason.RUNTIME_MISMATCH,
          expectedSha256Hex = manifest.bundleSha256Hex,
          message = "runtimeVersion mismatch: manifest=$manifestRuntime running=$running",
        )
      }
    }

    val bundleFile = File(slot, OtaPaths.BUNDLE_FILE_NAME)
    val bundleResult =
      verify(
        VerificationRequest(
          bundleFile = bundleFile,
          expectedSha256Hex = manifest.bundleSha256Hex,
          allowedRoot = slot,
          expectedSizeBytes = manifest.bundleSizeBytes,
        ),
      )
    if (!bundleResult.isVerified) {
      return bundleResult
    }

    for (asset in manifest.assets) {
      val assetFile = File(slot, asset.relativePath)
      if (PathGuard.resolveUnderRoot(assetFile, slot) == null) {
        return VerificationResult.rejected(
          reason = VerificationFailureReason.PATH_UNSAFE,
          expectedSha256Hex = asset.sha256Hex,
          message = "Asset path escapes slot: ${asset.relativePath}",
        )
      }
      val assetResult =
        verify(
          VerificationRequest(
            bundleFile = assetFile,
            expectedSha256Hex = asset.sha256Hex,
            allowedRoot = slot,
            expectedSizeBytes = asset.sizeBytes,
          ),
        )
      if (!assetResult.isVerified) {
        return assetResult.copy(
          message = "Asset ${asset.relativePath}: ${assetResult.message ?: assetResult.reason.name}",
        )
      }
    }

    return bundleResult
  }

  private fun parseManifest(manifestFile: File): Pair<ParsedManifest?, VerificationResult?> {
    return when (val result = ManifestCodec.parse(manifestFile)) {
      is ManifestParseResult.Ok -> result.manifest to null
      is ManifestParseResult.Err ->
        null to
          VerificationResult.rejected(
            reason = result.reason,
            message = result.message,
          )
    }
  }

  private fun verifyManifestChain(
    request: VerificationRequest,
    expectedHash: String,
    sizeBytes: Long,
  ): VerificationResult? {
    val wantsSignedManifest =
      request.manifestFile != null ||
        request.detachedSignatureBase64 != null ||
        request.trustedPublicKeys.isNotEmpty()
    if (!wantsSignedManifest) {
      return null
    }

    val requested =
      request.manifestFile
        ?: return VerificationResult.rejected(
          reason = VerificationFailureReason.MANIFEST_MISSING,
          expectedSha256Hex = expectedHash,
          bundleSizeBytes = sizeBytes,
        )
    val manifestFile = PathGuard.resolveUnderRoot(requested, request.allowedRoot)
    val signatureFile =
      manifestFile?.let {
        PathGuard.resolveUnderRoot(File(it.parentFile, "${it.name}.sig"), request.allowedRoot)
      }
    if (manifestFile == null || signatureFile == null) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.PATH_UNSAFE,
        expectedSha256Hex = expectedHash,
        bundleSizeBytes = sizeBytes,
        message = "Manifest or signature path is outside allowed root",
      )
    }

    if (!manifestFile.isFile) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.MANIFEST_MISSING,
        expectedSha256Hex = expectedHash,
        bundleSizeBytes = sizeBytes,
      )
    }

    val (parsed, parseFailure) = parseManifest(manifestFile)
    if (parseFailure != null) {
      return parseFailure.copy(
        expectedSha256Hex = expectedHash,
        bundleSizeBytes = sizeBytes,
      )
    }
    val manifest = parsed!!

    if (!constantTimeHashEquals(expectedHash, manifest.bundleSha256Hex)) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.HASH_MISMATCH,
        expectedSha256Hex = expectedHash,
        actualSha256Hex = manifest.bundleSha256Hex,
        bundleSizeBytes = sizeBytes,
        message = "Expected hash does not match signed manifest bundle hash",
      )
    }

    if (sizeBytes != manifest.bundleSizeBytes) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.SIZE_MISMATCH,
        expectedSha256Hex = expectedHash,
        bundleSizeBytes = sizeBytes,
        message = "Bundle size does not match the signed manifest",
      )
    }

    if (request.trustedPublicKeys.isEmpty()) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.SIGNATURE_MISSING,
        expectedSha256Hex = expectedHash,
        bundleSizeBytes = sizeBytes,
      )
    }

    val sigEncoded = request.detachedSignatureBase64 ?: readSignatureSidecar(signatureFile)
    if (sigEncoded.isNullOrEmpty()) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.SIGNATURE_MISSING,
        expectedSha256Hex = expectedHash,
        bundleSizeBytes = sizeBytes,
      )
    }

    val signatureBytes = Ed25519Verifier.decodeBase64Signature(sigEncoded)
    if (signatureBytes == null) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.MALFORMED_SIGNATURE,
        expectedSha256Hex = expectedHash,
        bundleSizeBytes = sizeBytes,
      )
    }

    if (!verifySignatureWithAnyKey(manifest.signingPayloadBytes, signatureBytes, request.trustedPublicKeys)) {
      return VerificationResult.rejected(
        reason = VerificationFailureReason.SIGNATURE_INVALID,
        expectedSha256Hex = expectedHash,
        bundleSizeBytes = sizeBytes,
      )
    }

    request.runningRuntimeVersion?.let { running ->
      val manifestRuntime = manifest.runtimeVersion
      if (manifestRuntime != running) {
        return VerificationResult.rejected(
          reason = VerificationFailureReason.RUNTIME_MISMATCH,
          expectedSha256Hex = expectedHash,
          bundleSizeBytes = sizeBytes,
          message = "runtimeVersion mismatch",
        )
      }
    }

    return null
  }

  private fun hashFile(file: File): ByteArray? =
    try {
      SafeFiles.open(file).use { input ->
        val digest = MessageDigest.getInstance("SHA-256")
        val buffer = ByteArray(chunkSizeBytes)
        while (true) {
          val read = input.read(buffer)
          if (read <= 0) {
            break
          }
          digest.update(buffer, 0, read)
        }
        digest.digest()
      }
    } catch (_: Exception) {
      null
    }

  private fun readSignatureSidecar(signatureFile: File): String? {
    return try {
      if (!SafeFiles.isRegularFile(signatureFile)) {
        null
      } else {
        String(SafeFiles.readBytes(signatureFile), Charsets.UTF_8)
          .trim { it == ' ' || it == '\t' || it == '\r' || it == '\n' }
          .takeIf { it.isNotEmpty() }
      }
    } catch (_: Exception) {
      null
    }
  }

  private fun verifySignatureWithAnyKey(
    message: ByteArray,
    signature: ByteArray,
    publicKeys: List<ByteArray>,
  ): Boolean =
    publicKeys.any { key ->
      Ed25519Verifier.verify(message, signature, key)
    }

  private fun constantTimeHashEquals(expected: String, actual: String): Boolean {
    if (expected.length != actual.length) {
      return false
    }
    val a = expected.lowercase().toByteArray(Charsets.UTF_8)
    val b = actual.lowercase().toByteArray(Charsets.UTF_8)
    return MessageDigest.isEqual(a, b)
  }

  companion object {
    const val DEFAULT_CHUNK_SIZE_BYTES: Int = 64 * 1024
  }
}
