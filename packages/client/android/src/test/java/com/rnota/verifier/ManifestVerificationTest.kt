package com.rnota.verifier

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.security.KeyPair
import java.security.KeyPairGenerator
import java.security.Signature
import java.util.Base64

/** Mirrored by `ManifestVerificationTests.swift`. */
class ManifestVerificationTest {
  private val verifier = BundleVerifier()
  private val keys: KeyPair = KeyPairGenerator.getInstance("Ed25519").generateKeyPair()
  private val publicKey = keys.public.encoded.takeLast(32).toByteArray()

  private val fixtures =
    File(checkNotNull(System.getProperty("rnota.fixtures")) { "rnota.fixtures is not set" }, "manifest")

  /** The same files are accepted and rejected on both platforms. */
  @Test
  fun sharedStructureCases() {
    val cases = File(fixtures, "cases.txt").readLines().filter { it.isNotBlank() && !it.startsWith("#") }
    assertTrue(cases.size >= 30)
    for (line in cases) {
      val (name, expected) = line.split(' ')
      val actual =
        when (val result = ManifestCodec.parse(File(fixtures, name).readBytes())) {
          is ManifestParseResult.Ok -> "OK"
          is ManifestParseResult.Err -> result.reason.name
        }
      assertEquals(name, expected, actual)
    }
  }

  @Test
  fun signedManifest_isAcceptedWithEveryField() {
    val text = manifest()
    val manifest = (verify(text) as ManifestVerification.Verified).manifest
    assertEquals("rel-1", manifest.releaseId)
    assertEquals(5L, manifest.sequence)
    assertEquals("1.0.0", manifest.runtimeVersion)
    assertEquals(2048L, manifest.packageSizeBytes)
    assertEquals("a".repeat(64), manifest.packageSha256Hex)
    assertEquals(100L, manifest.bundleSizeBytes)
    assertEquals(listOf(10L), manifest.assets.map { it.sizeBytes })
  }

  @Test
  fun aChangedValueInAnySignedField_failsTheSignature() {
    val signature = sign(manifest())
    val changes =
      mapOf(
        "releaseId" to manifest(releaseId = "rel-2"),
        "sequence" to manifest(sequence = 6),
        "runtimeVersion" to manifest(runtimeVersion = "1.0.1"),
        "package.size" to manifest(packageSize = 2049),
        "package.sha256" to manifest(packageHash = "d".repeat(64)),
        "bundle.size" to manifest(bundleSize = 101),
        "asset.size" to manifest(assetSize = 11),
      )
    for ((field, text) in changes) {
      assertRejected(field, VerificationFailureReason.SIGNATURE_INVALID, verify(text, signature))
    }
  }

  /** A correctly signed manifest from before releaseId, sequence, package and sizes. */
  @Test
  fun signedManifestInTheOldFormat_isRejected() {
    val old =
      """{"schemaVersion":1,"runtimeVersion":"1.0.0","bundle":{"file":"bundle.hbc","sha256":"${"b".repeat(64)}"}}"""
    assertRejected("old", VerificationFailureReason.MANIFEST_INVALID, verify(old))
  }

  @Test
  fun otherReleaseOrRuntime_isRejected() {
    val text = manifest()
    assertRejected("release", VerificationFailureReason.RELEASE_MISMATCH, verify(text, releaseId = "rel-2"))
    assertRejected("runtime", VerificationFailureReason.RUNTIME_MISMATCH, verify(text, runtime = "2.0.0"))
  }

  @Test
  fun missingOrBadSignature_isRejected() {
    val text = manifest()
    assertRejected("null", VerificationFailureReason.SIGNATURE_MISSING, verify(text, signature = null))
    assertRejected("blank", VerificationFailureReason.SIGNATURE_MISSING, verify(text, signature = " \n"))
    assertRejected("garbage", VerificationFailureReason.MALFORMED_SIGNATURE, verify(text, signature = "nope"))
    assertRejected("no keys", VerificationFailureReason.SIGNATURE_MISSING, verify(text, trusted = emptyList()))
    val other = KeyPairGenerator.getInstance("Ed25519").generateKeyPair()
    val otherKey = other.public.encoded.takeLast(32).toByteArray()
    assertRejected("other key", VerificationFailureReason.SIGNATURE_INVALID, verify(text, trusted = listOf(otherKey)))
    assertTrue(verify(text, trusted = listOf(otherKey, publicKey)) is ManifestVerification.Verified)
  }

  @Test
  fun oversizedManifest_isRejected() {
    val text = manifest() + " ".repeat(ManifestCodec.MAX_MANIFEST_BYTES)
    assertRejected("oversized", VerificationFailureReason.MANIFEST_INVALID, verify(text))
  }

  /** The same value is asserted on iOS: it is what the rejected-release list stores. */
  @Test
  fun payloadHash_matchesAcrossPlatforms() {
    val parsed = ManifestCodec.parse(File(fixtures, "valid.json").readBytes()) as ManifestParseResult.Ok
    assertEquals(
      "0cf41d0efa6a81c177e6d46dbcafc0bb22cfb51bb6434a0ec042ed9bf08ba889",
      parsed.manifest.payloadSha256Hex,
    )
  }

  private fun manifest(
    releaseId: String = "rel-1",
    sequence: Long = 5,
    runtimeVersion: String = "1.0.0",
    packageSize: Long = 2048,
    packageHash: String = "a".repeat(64),
    bundleSize: Long = 100,
    assetSize: Long = 10,
  ): String =
    """{"schemaVersion":1,"releaseId":"$releaseId","sequence":$sequence,"runtimeVersion":"$runtimeVersion",""" +
      """"package":{"size":$packageSize,"sha256":"$packageHash"},""" +
      """"bundle":{"file":"bundle.hbc","sha256":"${"b".repeat(64)}","size":$bundleSize},""" +
      """"assets":[{"path":"assets/icon.png","sha256":"${"c".repeat(64)}","size":$assetSize}]}"""

  private fun sign(manifest: String): String {
    val payload = CanonicalJson.encode(checkNotNull(StrictJson.parseObject(manifest.toByteArray())))
    val signer = Signature.getInstance("Ed25519")
    signer.initSign(keys.private)
    signer.update(payload)
    return Base64.getEncoder().encodeToString(signer.sign())
  }

  private fun verify(
    manifest: String,
    signature: String? = sign(manifest),
    releaseId: String = "rel-1",
    runtime: String = "1.0.0",
    trusted: List<ByteArray> = listOf(publicKey),
  ): ManifestVerification = verifier.verifyManifest(manifest.toByteArray(), signature, trusted, releaseId, runtime)

  private fun assertRejected(
    label: String,
    reason: VerificationFailureReason,
    result: ManifestVerification,
  ) {
    assertEquals(label, reason, (result as? ManifestVerification.Rejected)?.reason)
  }
}
