package com.rnota.verifier

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

/** Golden vectors shared byte for byte with `CanonicalJsonVectorTests.swift`. */
class CanonicalJsonVectorsTest {
  @get:Rule
  val temp = TemporaryFolder()

  private val fixtures =
    File(checkNotNull(System.getProperty("rnota.fixtures")) { "rnota.fixtures is not set" })

  @Test
  fun validVectors_encodeByteForByte() {
    val inputs = vectors("canonical-json/valid", ".input.json")
    for (input in inputs) {
      val expected = File(input.path.removeSuffix(".input.json") + ".canonical.json").readBytes()
      val parsed = StrictJson.parseObject(input.readBytes())
      assertNotNull(input.name, parsed)
      val encoded = CanonicalJson.encode(parsed!!)
      assertArrayEquals(input.name, expected, encoded)
      // Canonical output is itself valid input and a fixed point.
      assertArrayEquals(input.name, expected, CanonicalJson.encode(StrictJson.parseObject(encoded)!!))
    }
  }

  @Test
  fun invalidVectors_areRejected() {
    for (input in vectors("canonical-json/invalid", ".json")) {
      assertNull(input.name, StrictJson.parseObject(input.readBytes()))
    }
  }

  @Test
  fun signedSlotFixture_verifies() {
    val source = File(fixtures, "signed-slot")
    val root = temp.newFolder("ota-root")
    val slot = File(root, "slots/fixture")
    source.copyRecursively(slot)
    val publicKey =
      File(source, "public-key.hex").readText().trim().chunked(2).map { it.toInt(16).toByte() }.toByteArray()

    val result =
      BundleVerifier().verifySlot(
        slotDirectory = slot,
        trustedPublicKeys = listOf(publicKey),
        allowedRoot = root,
        runningRuntimeVersion = "0.82.1-hermes",
      )

    assertEquals(result.message, VerificationFailureReason.NONE, result.reason)
  }

  private fun vectors(
    directory: String,
    suffix: String,
  ): List<File> {
    val files = File(fixtures, directory).listFiles { file -> file.name.endsWith(suffix) }.orEmpty().sorted()
    assertTrue("no vectors in $directory", files.isNotEmpty())
    return files
  }
}
