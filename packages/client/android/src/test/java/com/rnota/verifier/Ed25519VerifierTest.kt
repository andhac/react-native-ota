package com.rnota.verifier

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.math.BigInteger
import java.security.NoSuchAlgorithmException
import java.security.Security
import java.security.Signature

/** Mirrored by `Ed25519VerifierTests.swift`. */
class Ed25519VerifierTest {
  private class Vector(
    val name: String,
    val publicKey: ByteArray,
    val message: ByteArray,
    val signature: ByteArray,
  )

  private val vectors: List<Vector> =
    File(checkNotNull(System.getProperty("rnota.fixtures")) { "rnota.fixtures is not set" })
      .resolve("ed25519/rfc8032.txt")
      .readLines()
      .filter { it.isNotBlank() && !it.startsWith("#") }
      .map { line ->
        val (name, publicKey, message, signature) = line.split(' ')
        Vector(name, hex(publicKey), hex(message.removePrefix("-")), hex(signature))
      }

  @Test
  fun rfc8032Vectors_verify() {
    assertEquals(5, vectors.size)
    for (vector in vectors) {
      assertTrue(vector.name, verify(vector))
    }
  }

  @Test
  fun anyFlippedSignatureBit_isRejected() {
    val vector = vectors.first { it.name == "SHA(abc)" }
    for (bit in 0 until vector.signature.size * 8) {
      assertFalse("bit $bit", verify(vector, signature = flip(vector.signature, bit)))
    }
  }

  @Test
  fun anyFlippedMessageBit_orChangedLength_isRejected() {
    val vector = vectors.first { it.name == "SHA(abc)" }
    for (bit in 0 until vector.message.size * 8) {
      assertFalse("bit $bit", verify(vector, message = flip(vector.message, bit)))
    }
    assertFalse(verify(vector, message = vector.message + 0))
    assertFalse(verify(vector, message = vector.message.copyOf(vector.message.size - 1)))
  }

  @Test
  fun anyFlippedPublicKeyBit_isRejected() {
    val vector = vectors.first { it.name == "SHA(abc)" }
    for (bit in 0 until vector.publicKey.size * 8) {
      assertFalse("bit $bit", verify(vector, publicKey = flip(vector.publicKey, bit)))
    }
  }

  @Test
  fun signatureWithANonCanonicalScalar_isRejected() {
    // S + L satisfies the curve equation just as S does; RFC 8032 requires S < L.
    val order = BigInteger.ONE.shiftLeft(252) + BigInteger("27742317777372353535851937790883648493")
    for (vector in vectors) {
      val s = BigInteger(1, vector.signature.copyOfRange(32, 64).reversedArray()) + order
      val bytes = s.toByteArray().reversedArray().copyOf(32)
      val signature = vector.signature.copyOfRange(0, 32) + bytes
      assertFalse(vector.name, verify(vector, signature = signature))
    }
  }

  @Test
  fun wrongLengths_areRejected() {
    val vector = vectors.first()
    assertFalse(verify(vector, signature = vector.signature.copyOf(63)))
    assertFalse(verify(vector, signature = vector.signature + 0))
    assertFalse(verify(vector, publicKey = vector.publicKey.copyOf(31)))
    assertFalse(verify(vector, publicKey = vector.publicKey + 0))
    assertFalse(verify(vector, publicKey = ByteArray(0)))
  }

  /** Android below API 33 has no platform Ed25519. */
  @Test
  fun verification_doesNotNeedAPlatformProvider() {
    val removed = Security.getProviders("Signature.Ed25519").orEmpty()
    val positions = removed.map { Security.getProviders().indexOf(it) + 1 }
    try {
      removed.forEach { Security.removeProvider(it.name) }
      assertThrows(NoSuchAlgorithmException::class.java) { Signature.getInstance("Ed25519") }
      assertTrue(vectors.all { verify(it) })
    } finally {
      removed.zip(positions).sortedBy { it.second }.forEach { (provider, position) ->
        Security.insertProviderAt(provider, position)
      }
    }
  }

  private fun verify(
    vector: Vector,
    message: ByteArray = vector.message,
    signature: ByteArray = vector.signature,
    publicKey: ByteArray = vector.publicKey,
  ): Boolean = Ed25519Verifier.verify(message, signature, publicKey)

  private fun flip(
    bytes: ByteArray,
    bit: Int,
  ): ByteArray =
    bytes.copyOf().also { it[bit / 8] = (it[bit / 8].toInt() xor (1 shl (bit % 8))).toByte() }

  private fun hex(text: String): ByteArray = text.chunked(2).map { it.toInt(16).toByte() }.toByteArray()
}
