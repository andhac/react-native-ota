package com.rnota.verifier

import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.file.Files
import java.security.KeyPairGenerator
import java.security.MessageDigest
import java.security.PrivateKey
import java.security.Signature
import java.util.Base64

/** Mirrored case for case by `VerifierHardeningTests.swift`. */
class VerifierHardeningTest {
  @get:Rule
  val temp = TemporaryFolder()

  private lateinit var root: File
  private lateinit var slot: File
  private lateinit var privateKey: PrivateKey
  private lateinit var publicKey: ByteArray

  private val verifier = BundleVerifier()
  private val bundleBytes = "bundle".toByteArray()
  private val assetBytes = "asset".toByteArray()

  @Before
  fun setUp() {
    root = temp.newFolder("ota-root")
    slot = File(root, "slots/a").apply { mkdirs() }
    File(slot, "bundle.hbc").writeBytes(bundleBytes)
    val keyPair = KeyPairGenerator.getInstance("Ed25519").generateKeyPair()
    privateKey = keyPair.private
    publicKey = keyPair.public.encoded.takeLast(32).toByteArray()
  }

  @Test
  fun schemaVersion_mustBeExactlyOne() {
    for (value in listOf("\"1\"", "2", "0", "1.0", "-1", "null", "true", "{}")) {
      writeSigned(manifest(schemaVersion = value))
      assertEquals(value, VerificationFailureReason.MANIFEST_INVALID, verifySlot().reason)
    }
    writeSigned(manifest(schemaVersion = "1"))
    assertEquals(VerificationFailureReason.NONE, verifySlot().reason)
  }

  @Test
  fun runtimeVersion_wrongType_rejects() {
    writeSigned(manifest(runtime = "\"runtimeVersion\":2,"))
    assertEquals(VerificationFailureReason.MANIFEST_INVALID, verifySlot(running = "1.0.0").reason)
  }

  @Test
  fun runtimeVersion_missing_rejects() {
    writeSigned(manifest(runtime = ""))
    assertEquals(VerificationFailureReason.MANIFEST_INVALID, verifySlot(running = "1.0.0").reason)
    assertEquals(VerificationFailureReason.MANIFEST_INVALID, verifySlot(running = null).reason)
  }

  @Test
  fun fileSize_differingFromTheSignedSize_rejects() {
    File(slot, "assets").mkdirs()
    File(slot, "assets/icon.png").writeBytes(assetBytes)
    writeSigned(manifest(assets = asset("assets/icon.png", size = assetBytes.size + 1)))
    assertEquals(VerificationFailureReason.SIZE_MISMATCH, verifySlot().reason)

    writeSigned(manifest())
    File(slot, "bundle.hbc").appendText("x")
    assertEquals(VerificationFailureReason.SIZE_MISMATCH, verifySlot().reason)
  }

  @Test
  fun bundleHash_withSurroundingWhitespace_rejects() {
    writeSigned(manifest(bundleHash = " ${sha256(bundleBytes)}"))
    assertEquals(VerificationFailureReason.MALFORMED_HASH, verifySlot().reason)
  }

  @Test
  fun signature_mustBePaddedBase64() {
    writeSigned(manifest())
    val sidecar = File(slot, "manifest.json.sig")
    sidecar.writeText(sidecar.readText().trim().trimEnd('='))
    assertEquals(VerificationFailureReason.MALFORMED_SIGNATURE, verifySlot().reason)
  }

  @Test
  fun signature_blankSidecar_isMissing() {
    writeSigned(manifest())
    File(slot, "manifest.json.sig").writeText(" \r\n")
    assertEquals(VerificationFailureReason.SIGNATURE_MISSING, verifySlot().reason)
  }

  @Test
  fun assetPaths_thatAreNotCanonicalRelativePaths_reject() {
    val unsafe =
      listOf(
        "../escape", "assets/../../escape", "assets/..", "/etc/passwd", "..\\\\escape", "assets\\\\icon.png",
        "./assets/icon.png", "assets//icon.png", "assets/", "", "assets/a\\u0000.png",
      )
    for (path in unsafe) {
      writeSigned(manifest(assets = asset(path)))
      assertEquals(path, VerificationFailureReason.PATH_UNSAFE, verifySlot().reason)
    }
  }

  @Test
  fun assetNames_containingTwoDots_areValid() {
    for (name in listOf("image..old.png", "..hidden", "trailing..")) {
      File(slot, "assets/$name").apply { parentFile!!.mkdirs() }.writeBytes(assetBytes)
      writeSigned(manifest(assets = asset("assets/$name")))
      assertEquals(name, VerificationFailureReason.NONE, verifySlot().reason)
    }
  }

  @Test
  fun symlinkedAsset_outsideSlot_rejects() {
    val outside = temp.newFile("outside.png").apply { writeBytes(assetBytes) }
    File(slot, "assets").mkdirs()
    Files.createSymbolicLink(File(slot, "assets/icon.png").toPath(), outside.toPath())
    writeSigned(manifest(assets = asset("assets/icon.png")))
    assertEquals(VerificationFailureReason.PATH_UNSAFE, verifySlot().reason)
  }

  @Test
  fun symlinkedAssetDirectory_outsideSlot_rejects() {
    val outside = temp.newFolder("outside-dir")
    File(outside, "icon.png").writeBytes(assetBytes)
    Files.createSymbolicLink(File(slot, "assets").toPath(), outside.toPath())
    writeSigned(manifest(assets = asset("assets/icon.png")))
    assertEquals(VerificationFailureReason.PATH_UNSAFE, verifySlot().reason)
  }

  @Test
  fun symlinkedBundle_intoSiblingSlot_rejects() {
    val sibling = File(root, "slots/b/bundle.hbc").apply { parentFile!!.mkdirs() }
    sibling.writeBytes(bundleBytes)
    writeSigned(manifest())
    File(slot, "bundle.hbc").delete()
    Files.createSymbolicLink(File(slot, "bundle.hbc").toPath(), sibling.toPath())
    assertEquals(VerificationFailureReason.PATH_UNSAFE, verifySlot().reason)
  }

  @Test
  fun symlinkedManifestOrSignature_outsideSlot_rejects() {
    for (name in listOf("manifest.json", "manifest.json.sig")) {
      writeSigned(manifest())
      val inside = File(slot, name)
      val outside = temp.newFile("outside-$name").apply { writeBytes(inside.readBytes()) }
      inside.delete()
      Files.createSymbolicLink(inside.toPath(), outside.toPath())
      assertEquals(name, VerificationFailureReason.PATH_UNSAFE, verifySlot().reason)
      inside.delete()
    }
  }

  @Test
  fun symlink_stayingInsideSlot_isAllowed() {
    File(slot, "assets").mkdirs()
    File(slot, "assets/real.png").writeBytes(assetBytes)
    Files.createSymbolicLink(File(slot, "assets/icon.png").toPath(), File(slot, "assets/real.png").toPath())
    writeSigned(manifest(assets = asset("assets/icon.png")))
    assertEquals(VerificationFailureReason.NONE, verifySlot().reason)
  }

  @Test
  fun verify_trustInputsWithoutManifest_rejects() {
    val result =
      verifier.verify(
        VerificationRequest(
          bundleFile = File(slot, "bundle.hbc"),
          expectedSha256Hex = sha256(bundleBytes),
          allowedRoot = root,
          trustedPublicKeys = listOf(publicKey),
        ),
      )
    assertEquals(VerificationFailureReason.MANIFEST_MISSING, result.reason)
  }

  @Test
  fun verify_manifestWithoutKeys_rejects() {
    writeSigned(manifest())
    val result = verifier.verify(request(File(slot, "manifest.json"), keys = emptyList()))
    assertEquals(VerificationFailureReason.SIGNATURE_MISSING, result.reason)
  }

  @Test
  fun verify_manifestOutsideRoot_rejects() {
    writeSigned(manifest())
    val outside = temp.newFile("manifest.json").apply { writeText(manifest()) }
    val result = verifier.verify(request(outside, keys = listOf(publicKey)))
    assertEquals(VerificationFailureReason.PATH_UNSAFE, result.reason)
  }

  private fun request(
    manifestFile: File,
    keys: List<ByteArray>,
  ) = VerificationRequest(
    bundleFile = File(slot, "bundle.hbc"),
    expectedSha256Hex = sha256(bundleBytes),
    allowedRoot = root,
    manifestFile = manifestFile,
    trustedPublicKeys = keys,
  )

  private fun manifest(
    schemaVersion: String = "1",
    runtime: String = "\"runtimeVersion\":\"1.0.0\",",
    bundleHash: String = sha256(bundleBytes),
    assets: String = "",
  ): String =
    "{\"schemaVersion\":$schemaVersion,$runtime" +
      "\"releaseId\":\"rel-1\",\"sequence\":1,\"package\":{\"size\":1,\"sha256\":\"${sha256(bundleBytes)}\"}," +
      "\"bundle\":{\"file\":\"bundle.hbc\",\"sha256\":\"$bundleHash\",\"size\":${bundleBytes.size}}," +
      "\"assets\":[$assets]}"

  private fun asset(
    jsonPath: String,
    size: Int = assetBytes.size,
  ): String = "{\"path\":\"$jsonPath\",\"sha256\":\"${sha256(assetBytes)}\",\"size\":$size}"

  /** Signs the canonical form. Manifests that do not parse get a dummy signature. */
  private fun writeSigned(manifest: String) {
    val bytes = manifest.toByteArray()
    File(slot, "manifest.json").writeBytes(bytes)
    val payload = StrictJson.parseObject(bytes)?.let { CanonicalJson.encode(it) } ?: bytes
    val signer = Signature.getInstance("Ed25519")
    signer.initSign(privateKey)
    signer.update(payload)
    File(slot, "manifest.json.sig").writeText(Base64.getEncoder().encodeToString(signer.sign()) + "\n")
  }

  private fun verifySlot(running: String? = "1.0.0"): VerificationResult =
    verifier.verifySlot(
      slotDirectory = slot,
      trustedPublicKeys = listOf(publicKey),
      allowedRoot = root,
      runningRuntimeVersion = running,
    )

  private fun sha256(bytes: ByteArray): String =
    MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
}
