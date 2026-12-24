package com.rnota.installer

import com.rnota.store.OtaStateCodec

/** The release to install, as the server offered it. Nothing here is trusted until verified. */
internal data class ReleaseOffer(
  val id: String,
  /** The exact text of manifest.json. */
  val manifest: String,
  /** Base64 Ed25519 signature. */
  val signature: String,
  val packageUrl: String,
)

/** Comes from the app's native build configuration, never from JavaScript. */
internal data class InstallerConfig(
  /** Raw 32-byte Ed25519 public keys. */
  val trustedPublicKeys: List<ByteArray>,
  val runtimeVersion: String,
  val maxPackageSize: Long = 200L * 1024 * 1024,
  val maxExtractedSize: Long = 512L * 1024 * 1024,
  /** Bytes that must stay free beyond what an install writes. */
  val freeSpaceReserve: Long = 50L * 1024 * 1024,
  val allowInsecureHttp: Boolean = false,
  /** Lowest release sequence this binary accepts; null for any. */
  val minimumSequence: Long? = null,
  /** With [allowInsecureHttp], still refuse plain HTTP to anything but the device itself. */
  val insecureHttpLoopbackOnly: Boolean = true,
) {
  internal fun problem(): String? =
    when {
      trustedPublicKeys.isEmpty() || trustedPublicKeys.any { it.size != 32 } -> "no usable trusted public key"
      runtimeVersion.isBlank() -> "runtimeVersion is not set"
      maxPackageSize <= 0 || maxExtractedSize <= 0 || freeSpaceReserve < 0 -> "invalid size limits"
      minimumSequence != null && OtaStateCodec.sanitizeSequence(minimumSequence) == null ->
        "minimumSequence is out of range"
      else -> null
    }
}

/** The same names on iOS; JavaScript sees them as written here. */
internal enum class InstallCode {
  /** Verified and waiting for the next launch. */
  STAGED,
  ALREADY_PENDING,
  ALREADY_ACTIVE,
  INSTALL_IN_PROGRESS,
  CANCELLED,
  NOT_CONFIGURED,
  INVALID_RELEASE,
  SIGNATURE_INVALID,
  INCOMPATIBLE_RUNTIME,
  STALE_RELEASE,
  ROLLED_BACK_RELEASE,
  RELEASE_IN_USE,
  ROLLBACK_PENDING,
  TOO_LARGE,
  INSUFFICIENT_SPACE,
  INSECURE_URL,
  NETWORK,
  PACKAGE_MISMATCH,
  PACKAGE_INVALID,
  STORAGE_ERROR,
}

internal data class InstallResult(
  val code: InstallCode,
  /** For logs; not stable. */
  val detail: String? = null,
  val httpStatus: Int? = null,
) {
  val isSuccess: Boolean
    get() = code == InstallCode.STAGED || code == InstallCode.ALREADY_PENDING || code == InstallCode.ALREADY_ACTIVE
}

internal enum class InstallPhase {
  DOWNLOADING,
  VERIFYING,
  STAGING,
}

/** Byte counts are set only while downloading. They can start above zero and can go back. */
internal data class InstallProgress(
  val releaseId: String,
  val phase: InstallPhase,
  val receivedBytes: Long? = null,
  val totalBytes: Long? = null,
)

/** Points between which an install can be cancelled or killed, in order. For tests. */
internal enum class InstallStep {
  STARTED,
  VERIFIED,
  ACCEPTED,
  DOWNLOADED,
  PACKAGE_CHECKED,
  EXTRACTING,
  EXTRACTED,
  METADATA_WRITTEN,
  SLOT_VERIFIED,

  /** From here on, under the coordinator's lock or done: cancelling has no effect. */
  COMMITTING,
  RENAMED,
  STAGED,
}
