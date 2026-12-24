package com.rnota.verifier

/** Outcome of [BundleVerifier.verifyManifest]. */
internal sealed class ManifestVerification {
  data class Verified(val manifest: ParsedManifest) : ManifestVerification()

  data class Rejected(
    val reason: VerificationFailureReason,
    val message: String? = null,
  ) : ManifestVerification()
}
