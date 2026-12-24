import Foundation

/// Deterministic encoding of the manifest signing payload. Must match `CanonicalJson.kt`.
///
/// Object keys are sorted by Unicode code point; no Unicode normalization; only `"`, `\\` and
/// U+0000..U+001F are escaped; number tokens are emitted exactly as parsed; no whitespace.
enum CanonicalJson {
  static func encode(_ value: JsonValue) -> Data {
    Data(encodeValue(value).utf8)
  }

  static func encodeValue(_ value: JsonValue) -> String {
    switch value {
    case let .str(s):
      return encodeString(s)
    case let .num(n):
      return n
    case let .bool(b):
      return b ? "true" : "false"
    case .null:
      return "null"
    case let .obj(entries):
      return encodeObject(entries)
    case let .arr(items):
      return encodeArray(items)
    }
  }

  private static func encodeObject(_ entries: [[UInt8]: JsonValue]) -> String {
    if entries.isEmpty { return "{}" }
    // UTF-8 byte order is code point order.
    let body =
      entries.keys.sorted { $0.lexicographicallyPrecedes($1) }
        .map { key in "\(encodeString(String(decoding: key, as: UTF8.self))):\(encodeValue(entries[key]!))" }
        .joined(separator: ",")
    return "{\(body)}"
  }

  private static func encodeArray(_ items: [JsonValue]) -> String {
    if items.isEmpty { return "[]" }
    return "[\(items.map(encodeValue).joined(separator: ","))]"
  }

  private static func encodeString(_ raw: String) -> String {
    var out = "\""
    for scalar in raw.unicodeScalars {
      switch scalar {
      case "\\": out += "\\\\"
      case "\"": out += "\\\""
      case "\u{08}": out += "\\b"
      case "\u{0C}": out += "\\f"
      case "\n": out += "\\n"
      case "\r": out += "\\r"
      case "\t": out += "\\t"
      default:
        if scalar.value < 0x20 {
          out += String(format: "\\u%04x", scalar.value)
        } else {
          out.unicodeScalars.append(scalar)
        }
      }
    }
    out += "\""
    return out
  }
}

struct ParsedManifest: Equatable {
  let runtimeVersion: String?
  let bundleSha256Hex: String
  let assets: [AssetEntry]
  let signingPayloadBytes: Data
}

enum ManifestParseResult: Equatable {
  case ok(ParsedManifest)
  case err(VerificationFailureReason, String?)
}

enum ManifestCodec {
  private static let supportedSchemaVersion = "1"

  static func parse(manifestFile: URL) -> ManifestParseResult {
    guard SafeFiles.isRegularFile(manifestFile) else {
      return .err(.manifestMissing, "manifest.json is missing")
    }
    guard let raw = SafeFiles.readData(manifestFile), !raw.isEmpty else {
      return .err(.manifestInvalid, "manifest is empty")
    }
    guard let root = StrictJson.parseObject(raw), case let .obj(entries) = root else {
      return .err(.manifestInvalid, "invalid JSON object")
    }
    guard case let .num(schemaVersion) = entries.member("schemaVersion") else {
      return .err(.manifestInvalid, "schemaVersion is required and must be a number")
    }
    guard schemaVersion == supportedSchemaVersion else {
      return .err(.manifestInvalid, "unsupported schemaVersion \(schemaVersion)")
    }
    let runtimeVersion: String?
    switch entries.member("runtimeVersion") {
    case nil: runtimeVersion = nil
    case let .str(value): runtimeVersion = value
    default: return .err(.manifestInvalid, "runtimeVersion must be a string")
    }
    guard case let .obj(bundleEntries) = entries.member("bundle") else {
      return .err(.manifestInvalid, "bundle object is required")
    }
    guard case let .str(bundleFileName) = bundleEntries.member("file") else {
      return .err(.manifestInvalid, "bundle.file is required")
    }
    if !bundleFileName.utf8.elementsEqual(OtaPaths.bundleFileName.utf8) {
      return .err(.bundleFilenameMismatch, "bundle.file must be \(OtaPaths.bundleFileName)")
    }
    guard case let .str(bundleHashRaw) = bundleEntries.member("sha256") else {
      return .err(.manifestInvalid, "bundle.sha256 is required")
    }
    guard let normalizedBundleHash = HexUtils.exactSha256Hex(bundleHashRaw) else {
      return .err(.malformedHash, "bundle.sha256 is malformed")
    }

    var assets: [AssetEntry] = []
    if let assetsNode = entries.member("assets") {
      switch assetsNode {
      case .null:
        break
      case let .arr(items):
        for item in items {
          guard case let .obj(assetEntries) = item else {
            return .err(.manifestInvalid, "asset must be object")
          }
          guard case let .str(path) = assetEntries.member("path") else {
            return .err(.manifestInvalid, "asset.path is required")
          }
          if !PathGuard.isSafeRelativePath(path) {
            return .err(.pathUnsafe, "asset path is not a canonical relative path")
          }
          guard case let .str(hashRaw) = assetEntries.member("sha256") else {
            return .err(.manifestInvalid, "asset.sha256 is required")
          }
          guard let normalized = HexUtils.exactSha256Hex(hashRaw) else {
            return .err(.malformedHash, "asset.sha256 is malformed")
          }
          assets.append(AssetEntry(relativePath: path, sha256Hex: normalized))
        }
      default:
        return .err(.manifestInvalid, "assets must be an array")
      }
    }

    return .ok(
      ParsedManifest(
        runtimeVersion: runtimeVersion,
        bundleSha256Hex: normalizedBundleHash,
        assets: assets,
        signingPayloadBytes: CanonicalJson.encode(root)
      )
    )
  }
}
