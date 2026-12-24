package com.rnota.verifier

import com.rnota.store.OtaPaths
import java.io.File

internal data class ParsedManifest(
  val runtimeVersion: String?,
  val bundleSha256Hex: String,
  val assets: List<AssetEntry>,
  /** Ed25519 signing payload — canonical JSON bytes (not raw file bytes). */
  val signingPayloadBytes: ByteArray,
)

internal data class AssetEntry(
  val relativePath: String,
  val sha256Hex: String,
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

  fun parse(manifestFile: File): ManifestParseResult {
    if (!manifestFile.isFile) {
      return ManifestParseResult.Err(
        reason = VerificationFailureReason.MANIFEST_MISSING,
        message = "manifest.json is missing",
      )
    }
    return try {
      val raw = SafeFiles.readBytes(manifestFile)
      if (raw.isEmpty()) {
        return ManifestParseResult.Err(VerificationFailureReason.MANIFEST_INVALID, "manifest is empty")
      }
      val root = StrictJson.parseObject(raw)
        ?: return ManifestParseResult.Err(VerificationFailureReason.MANIFEST_INVALID, "invalid JSON object")

      val schemaVersion = root.entries["schemaVersion"] as? JsonValue.Num
        ?: return ManifestParseResult.Err(
          VerificationFailureReason.MANIFEST_INVALID,
          "schemaVersion is required and must be a number",
        )
      if (schemaVersion.canonical != SUPPORTED_SCHEMA_VERSION) {
        return ManifestParseResult.Err(
          VerificationFailureReason.MANIFEST_INVALID,
          "unsupported schemaVersion ${schemaVersion.canonical}",
        )
      }

      val runtimeNode = root.entries["runtimeVersion"]
      if (runtimeNode != null && runtimeNode !is JsonValue.Str) {
        return ManifestParseResult.Err(VerificationFailureReason.MANIFEST_INVALID, "runtimeVersion must be a string")
      }

      val bundleObj = root.entries["bundle"] as? JsonValue.Obj
        ?: return ManifestParseResult.Err(VerificationFailureReason.MANIFEST_INVALID, "bundle object is required")

      val bundleFileValue = bundleObj.entries["file"]
      if (bundleFileValue !is JsonValue.Str) {
        return ManifestParseResult.Err(
          reason = VerificationFailureReason.MANIFEST_INVALID,
          message = "bundle.file is required",
        )
      }
      if (bundleFileValue.value != OtaPaths.BUNDLE_FILE_NAME) {
        return ManifestParseResult.Err(
          reason = VerificationFailureReason.BUNDLE_FILENAME_MISMATCH,
          message = "bundle.file must be ${OtaPaths.BUNDLE_FILE_NAME}",
        )
      }

      val bundleHashValue = bundleObj.entries["sha256"]
      if (bundleHashValue !is JsonValue.Str) {
        return ManifestParseResult.Err(VerificationFailureReason.MANIFEST_INVALID, "bundle.sha256 is required")
      }
      val normalizedBundleHash = HexUtils.exactSha256Hex(bundleHashValue.value)
        ?: return ManifestParseResult.Err(VerificationFailureReason.MALFORMED_HASH, "bundle.sha256 is malformed")

      val assets = mutableListOf<AssetEntry>()
      when (val assetsNode = root.entries["assets"]) {
        null, JsonValue.Null -> Unit
        is JsonValue.Arr -> {
          for (item in assetsNode.items) {
            val assetObj = item as? JsonValue.Obj
              ?: return ManifestParseResult.Err(VerificationFailureReason.MANIFEST_INVALID, "asset must be object")
            val pathValue = assetObj.entries["path"] as? JsonValue.Str
              ?: return ManifestParseResult.Err(VerificationFailureReason.MANIFEST_INVALID, "asset.path is required")
            if (!PathGuard.isSafeRelativePath(pathValue.value)) {
              return ManifestParseResult.Err(
                reason = VerificationFailureReason.PATH_UNSAFE,
                message = "asset path is not a canonical relative path",
              )
            }
            val hashValue = assetObj.entries["sha256"] as? JsonValue.Str
              ?: return ManifestParseResult.Err(VerificationFailureReason.MANIFEST_INVALID, "asset.sha256 is required")
            val normalized = HexUtils.exactSha256Hex(hashValue.value)
              ?: return ManifestParseResult.Err(VerificationFailureReason.MALFORMED_HASH, "asset.sha256 is malformed")
            assets.add(AssetEntry(pathValue.value, normalized))
          }
        }
        else ->
          return ManifestParseResult.Err(VerificationFailureReason.MANIFEST_INVALID, "assets must be an array")
      }

      ManifestParseResult.Ok(
        ParsedManifest(
          runtimeVersion = (runtimeNode as? JsonValue.Str)?.value,
          bundleSha256Hex = normalizedBundleHash,
          assets = assets,
          signingPayloadBytes = CanonicalJson.encode(root),
        ),
      )
    } catch (_: Exception) {
      ManifestParseResult.Err(VerificationFailureReason.MANIFEST_INVALID, "manifest parse failed")
    }
  }
}
