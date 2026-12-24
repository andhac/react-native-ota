package com.rnota.verifier

import com.rnota.store.OtaPaths
import java.io.File
import java.security.MessageDigest
import java.text.Normalizer

/** Every field is covered by the signature. */
internal data class ParsedManifest(
  /** Also the slot name. */
  val releaseId: String,
  /** Publishing order; higher is newer. At most 2^53 - 1. */
  val sequence: Long,
  val runtimeVersion: String,
  val packageSizeBytes: Long,
  val packageSha256Hex: String,
  val bundleSha256Hex: String,
  val bundleSizeBytes: Long,
  val assets: List<AssetEntry>,
  /** Ed25519 signing payload — canonical JSON bytes (not raw file bytes). */
  val signingPayloadBytes: ByteArray,
) {
  /** Identifies the signed content, however the manifest text was formatted. */
  val payloadSha256Hex: String
    get() = HexUtils.bytesToHex(MessageDigest.getInstance("SHA-256").digest(signingPayloadBytes))
}

internal data class AssetEntry(
  val relativePath: String,
  val sha256Hex: String,
  val sizeBytes: Long,
)

internal sealed class ManifestParseResult {
  data class Ok(val manifest: ParsedManifest) : ManifestParseResult()

  data class Err(
    val reason: VerificationFailureReason,
    val message: String? = null,
  ) : ManifestParseResult()
}

internal object ManifestCodec {
  private const val SUPPORTED_SCHEMA_VERSION = "1"

  /** Far above any real manifest; bounds what is parsed from the network. */
  const val MAX_MANIFEST_BYTES: Int = 4 * 1024 * 1024

  /** The largest integer that is exact in Kotlin, Swift and JavaScript. */
  const val MAX_SAFE_INTEGER: Long = (1L shl 53) - 1

  private val POSITIVE_INTEGER = Regex("^[1-9][0-9]{0,15}$")

  /** The folders Metro writes Android assets to. See BUNDLE_VERIFIER.md, "Asset paths". */
  private val ANDROID_ASSET_FOLDER = Regex("raw|drawable-(ldpi|mdpi|hdpi|xhdpi|xxhdpi|xxxhdpi|[1-9][0-9]*dpi)")

  /** Anything under `assets/`, or a file directly in one of the Android folders. */
  private fun isAssetPath(path: String): Boolean {
    if (path.startsWith("${OtaPaths.ASSETS_DIR_NAME}/")) return true
    val parts = path.split('/')
    return parts.size == 2 && ANDROID_ASSET_FOLDER.matches(parts[0])
  }

  private class Invalid(
    val reason: VerificationFailureReason,
    message: String,
  ) : Exception(message)

  fun parse(manifestFile: File): ManifestParseResult {
    if (!manifestFile.isFile) {
      return ManifestParseResult.Err(
        reason = VerificationFailureReason.MANIFEST_MISSING,
        message = "manifest.json is missing",
      )
    }
    if (manifestFile.length() > MAX_MANIFEST_BYTES) {
      return ManifestParseResult.Err(VerificationFailureReason.MANIFEST_INVALID, "manifest is too large")
    }
    return try {
      parse(SafeFiles.readBytes(manifestFile))
    } catch (_: Exception) {
      ManifestParseResult.Err(VerificationFailureReason.MANIFEST_INVALID, "manifest parse failed")
    }
  }

  fun parse(raw: ByteArray): ManifestParseResult =
    try {
      ManifestParseResult.Ok(read(raw))
    } catch (e: Invalid) {
      ManifestParseResult.Err(e.reason, e.message)
    } catch (_: Exception) {
      ManifestParseResult.Err(VerificationFailureReason.MANIFEST_INVALID, "manifest parse failed")
    }

  private fun read(raw: ByteArray): ParsedManifest {
    if (raw.isEmpty()) invalid("manifest is empty")
    if (raw.size > MAX_MANIFEST_BYTES) invalid("manifest is too large")
    val root = StrictJson.parseObject(raw) ?: invalid("invalid JSON object")

    val schemaVersion =
      root.entries["schemaVersion"] as? JsonValue.Num ?: invalid("schemaVersion is required and must be a number")
    if (schemaVersion.canonical != SUPPORTED_SCHEMA_VERSION) {
      invalid("unsupported schemaVersion ${schemaVersion.canonical}")
    }

    val releaseId = string(root, "releaseId", "releaseId")
    if (!OtaPaths.SLOT_ID_REGEX.matches(releaseId)) invalid("releaseId is not a valid release id")
    val sequence = positiveInteger(root, "sequence", "sequence")
    val runtimeVersion = string(root, "runtimeVersion", "runtimeVersion")
    if (runtimeVersion.isEmpty()) invalid("runtimeVersion must not be empty")

    val packageObj = root.entries["package"] as? JsonValue.Obj ?: invalid("package object is required")
    val packageSize = positiveInteger(packageObj, "size", "package.size")
    val packageHash = sha256(packageObj, "package.sha256")

    val bundleObj = root.entries["bundle"] as? JsonValue.Obj ?: invalid("bundle object is required")
    if (string(bundleObj, "file", "bundle.file") != OtaPaths.BUNDLE_FILE_NAME) {
      throw Invalid(
        VerificationFailureReason.BUNDLE_FILENAME_MISMATCH,
        "bundle.file must be ${OtaPaths.BUNDLE_FILE_NAME}",
      )
    }
    val bundleHash = sha256(bundleObj, "bundle.sha256")
    val bundleSize = positiveInteger(bundleObj, "size", "bundle.size")

    return ParsedManifest(
      releaseId = releaseId,
      sequence = sequence,
      runtimeVersion = runtimeVersion,
      packageSizeBytes = packageSize,
      packageSha256Hex = packageHash,
      bundleSha256Hex = bundleHash,
      bundleSizeBytes = bundleSize,
      assets = assets(root.entries["assets"], bundleSize),
      signingPayloadBytes = CanonicalJson.encode(root),
    )
  }

  private fun assets(
    node: JsonValue?,
    bundleSize: Long,
  ): List<AssetEntry> {
    val items =
      when (node) {
        null, JsonValue.Null -> return emptyList()
        is JsonValue.Arr -> node.items
        else -> invalid("assets must be an array")
      }

    val result = mutableListOf<AssetEntry>()
    val files = hashSetOf<String>()
    val directories = hashSetOf<String>()
    var total = bundleSize
    for (item in items) {
      val asset = item as? JsonValue.Obj ?: invalid("asset must be object")
      val path = string(asset, "path", "asset.path")
      if (!PathGuard.isSafeRelativePath(path) || !isAssetPath(path)) {
        throw Invalid(
          VerificationFailureReason.PATH_UNSAFE,
          "asset path is not a canonical relative path in an allowed folder",
        )
      }
      // Names that some file systems treat as the same must be distinct here on every platform.
      val key = Normalizer.normalize(path, Normalizer.Form.NFD).lowercase()
      val parents = key.indices.filter { key[it] == '/' }.map { key.substring(0, it) }
      if (key in directories || parents.any { it in files } || !files.add(key)) {
        invalid("asset paths collide")
      }
      directories.addAll(parents)

      val size = positiveInteger(asset, "size", "asset.size")
      if (size > MAX_SAFE_INTEGER - total) invalid("total size is too large")
      total += size
      result.add(AssetEntry(path, sha256(asset, "asset.sha256"), size))
    }
    return result
  }

  private fun string(
    obj: JsonValue.Obj,
    key: String,
    name: String,
  ): String = (obj.entries[key] as? JsonValue.Str)?.value ?: invalid("$name is required and must be a string")

  private fun positiveInteger(
    obj: JsonValue.Obj,
    key: String,
    name: String,
  ): Long {
    val token = (obj.entries[key] as? JsonValue.Num)?.canonical
    val value = token?.takeIf { POSITIVE_INTEGER.matches(it) }?.toLong()
    if (value == null || value > MAX_SAFE_INTEGER) invalid("$name must be an integer from 1 to 2^53 - 1")
    return value
  }

  private fun sha256(
    obj: JsonValue.Obj,
    name: String,
  ): String =
    HexUtils.exactSha256Hex(string(obj, "sha256", name))
      ?: throw Invalid(VerificationFailureReason.MALFORMED_HASH, "$name is malformed")

  private fun invalid(message: String): Nothing = throw Invalid(VerificationFailureReason.MANIFEST_INVALID, message)
}
