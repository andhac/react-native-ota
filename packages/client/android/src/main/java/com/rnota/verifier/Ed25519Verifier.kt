package com.rnota.verifier

import org.bouncycastle.crypto.params.Ed25519PublicKeyParameters
import org.bouncycastle.crypto.signers.Ed25519Signer
import org.bouncycastle.util.encoders.Base64

/**
 * Ed25519 detached signature verification (ARCHITECTURE.md M5 / M14).
 *
 * Uses BouncyCastle's lightweight API on every API level, because the platform
 * `java.security` has no Ed25519 before Android 13. No JCA provider is registered,
 * so the host app's security providers are unaffected. No private keys on device.
 */
internal object Ed25519Verifier {
  /** Raw 32-byte Ed25519 public key. */
  fun verify(
    message: ByteArray,
    signature: ByteArray,
    rawPublicKey: ByteArray,
  ): Boolean {
    if (rawPublicKey.size != 32 || signature.size != 64) {
      return false
    }
    return try {
      val signer = Ed25519Signer()
      signer.init(false, Ed25519PublicKeyParameters(rawPublicKey, 0))
      signer.update(message, 0, message.size)
      signer.verifySignature(signature)
    } catch (_: Exception) {
      // Includes a public key that is not a point on the curve.
      false
    }
  }

  /** Exactly 88 padded base64 characters, optionally surrounded by space / tab / CR / LF. */
  fun decodeBase64Signature(encoded: String): ByteArray? {
    val trimmed = encoded.trim { it == ' ' || it == '\t' || it == '\r' || it == '\n' }
    if (!SIGNATURE_BASE64.matches(trimmed)) {
      return null
    }
    return Base64.decode(trimmed)
  }

  private val SIGNATURE_BASE64 = Regex("^[A-Za-z0-9+/]{86}==$")
}
