package com.rnota.verifier

/**
 * Typed rejection reasons aligned with ARCHITECTURE.md M5 (`E_*` codes).
 */
internal enum class VerificationFailureReason {
  NONE,
  BUNDLE_MISSING,
  BUNDLE_UNREADABLE,
  BUNDLE_EMPTY,
  SIZE_MISMATCH,
  HASH_MISMATCH,
  MALFORMED_HASH,
  /** E_SIG */
  SIGNATURE_INVALID,
  SIGNATURE_MISSING,
  MALFORMED_SIGNATURE,
  MANIFEST_MISSING,
  MANIFEST_INVALID,
  /** E_RUNTIME_MISMATCH */
  RUNTIME_MISMATCH,
  /** Path outside allowed root / traversal (E_ZIP_UNSAFE analogue for paths). */
  PATH_UNSAFE,
  /** manifest.bundle.file is missing, redirects, or not bundle.hbc. */
  BUNDLE_FILENAME_MISMATCH,
  /** The signed releaseId is not the release being installed. */
  RELEASE_MISMATCH,
  INTERNAL_ERROR,
}
