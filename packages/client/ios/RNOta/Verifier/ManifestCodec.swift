import CryptoKit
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

/// Every field is covered by the signature.
struct ParsedManifest: Equatable {
  /// Also the slot name.
  let releaseId: String
  /// Publishing order; higher is newer. At most 2^53 - 1.
  let sequence: Int64
  let runtimeVersion: String
  let packageSizeBytes: Int64
  let packageSha256Hex: String
  let bundleSha256Hex: String
  let bundleSizeBytes: Int64
  let assets: [AssetEntry]
  let signingPayloadBytes: Data

  /// Identifies the signed content, however the manifest text was formatted.
  var payloadSha256Hex: String {
    SHA256.hash(data: signingPayloadBytes).map { String(format: "%02x", $0) }.joined()
  }
}

enum ManifestParseResult: Equatable {
  case ok(ParsedManifest)
  case err(VerificationFailureReason, String?)
}

enum ManifestCodec {
  private static let supportedSchemaVersion = "1"

  /// Far above any real manifest; bounds what is parsed from the network.
  static let maxManifestBytes = 4 * 1024 * 1024

  /// The largest integer that is exact in Kotlin, Swift and JavaScript.
  static let maxSafeInteger: Int64 = (1 << 53) - 1

  private struct Invalid: Error {
    let reason: VerificationFailureReason
    let message: String

    init(_ message: String, _ reason: VerificationFailureReason = .manifestInvalid) {
      self.reason = reason
      self.message = message
    }
  }

  static func parse(manifestFile: URL) -> ManifestParseResult {
    guard SafeFiles.isRegularFile(manifestFile) else {
      return .err(.manifestMissing, "manifest.json is missing")
    }
    let attributes = try? FileManager.default.attributesOfItem(atPath: manifestFile.path)
    guard let size = (attributes?[.size] as? NSNumber)?.intValue, size <= maxManifestBytes else {
      return .err(.manifestInvalid, "manifest is too large")
    }
    guard let raw = SafeFiles.readData(manifestFile) else {
      return .err(.manifestInvalid, "manifest parse failed")
    }
    return parse(raw)
  }

  static func parse(_ raw: Data) -> ManifestParseResult {
    do {
      return .ok(try read(raw))
    } catch let error as Invalid {
      return .err(error.reason, error.message)
    } catch {
      return .err(.manifestInvalid, "manifest parse failed")
    }
  }

  private static func read(_ raw: Data) throws -> ParsedManifest {
    if raw.isEmpty { throw Invalid("manifest is empty") }
    if raw.count > maxManifestBytes { throw Invalid("manifest is too large") }
    guard let root = StrictJson.parseObject(raw), case let .obj(entries) = root else {
      throw Invalid("invalid JSON object")
    }

    guard case let .num(schemaVersion) = entries.member("schemaVersion") else {
      throw Invalid("schemaVersion is required and must be a number")
    }
    guard schemaVersion == supportedSchemaVersion else {
      throw Invalid("unsupported schemaVersion \(schemaVersion)")
    }

    let releaseId = try string(entries, "releaseId", "releaseId")
    guard OtaStateCodec.isValidSlotId(releaseId) else { throw Invalid("releaseId is not a valid release id") }
    let sequence = try positiveInteger(entries, "sequence", "sequence")
    let runtimeVersion = try string(entries, "runtimeVersion", "runtimeVersion")
    if runtimeVersion.utf8.isEmpty { throw Invalid("runtimeVersion must not be empty") }

    guard case let .obj(packageEntries) = entries.member("package") else {
      throw Invalid("package object is required")
    }
    let packageSize = try positiveInteger(packageEntries, "size", "package.size")
    let packageHash = try sha256(packageEntries, "package.sha256")

    guard case let .obj(bundleEntries) = entries.member("bundle") else {
      throw Invalid("bundle object is required")
    }
    let bundleFileName = try string(bundleEntries, "file", "bundle.file")
    guard bundleFileName.utf8.elementsEqual(OtaPaths.bundleFileName.utf8) else {
      throw Invalid("bundle.file must be \(OtaPaths.bundleFileName)", .bundleFilenameMismatch)
    }
    let bundleHash = try sha256(bundleEntries, "bundle.sha256")
    let bundleSize = try positiveInteger(bundleEntries, "size", "bundle.size")

    return ParsedManifest(
      releaseId: releaseId,
      sequence: sequence,
      runtimeVersion: runtimeVersion,
      packageSizeBytes: packageSize,
      packageSha256Hex: packageHash,
      bundleSha256Hex: bundleHash,
      bundleSizeBytes: bundleSize,
      assets: try assets(entries.member("assets"), bundleSize: bundleSize),
      signingPayloadBytes: CanonicalJson.encode(root)
    )
  }

  /// Anything under `assets/`, or a file directly in one of the folders Metro writes Android
  /// assets to. See BUNDLE_VERIFIER.md, "Asset paths".
  private static func isAssetPath(_ path: String) -> Bool {
    if path.utf8.starts(with: "\(OtaPaths.assetsDirName)/".utf8) { return true }
    // Bytes, because a combining mark after "/" would join it into one `Character`.
    let parts = path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
    return parts.count == 2 && isAndroidAssetFolder(Array(parts[0]))
  }

  private static func isAndroidAssetFolder(_ folder: [UInt8]) -> Bool {
    if folder == Array("raw".utf8) { return true }
    let prefix = Array("drawable-".utf8)
    guard folder.starts(with: prefix) else { return false }
    let density = Array(folder.dropFirst(prefix.count))
    let named = ["ldpi", "mdpi", "hdpi", "xhdpi", "xxhdpi", "xxxhdpi"]
    if named.contains(where: { $0.utf8.elementsEqual(density) }) { return true }
    // Any other scale: a number followed by "dpi".
    guard density.count > 3, density.suffix(3).elementsEqual("dpi".utf8) else { return false }
    let digits = density.dropLast(3)
    let zero = UInt8(ascii: "0"), nine = UInt8(ascii: "9")
    return digits.first != zero && digits.allSatisfy { $0 >= zero && $0 <= nine }
  }

  private static func assets(_ node: JsonValue?, bundleSize: Int64) throws -> [AssetEntry] {
    let items: [JsonValue]
    switch node {
    case nil, .null: return []
    case let .arr(values): items = values
    default: throw Invalid("assets must be an array")
    }

    var result: [AssetEntry] = []
    var files: Set<[UInt8]> = []
    var directories: Set<[UInt8]> = []
    var total = bundleSize
    for item in items {
      guard case let .obj(asset) = item else { throw Invalid("asset must be object") }
      let path = try string(asset, "path", "asset.path")
      guard PathGuard.isSafeRelativePath(path), isAssetPath(path) else {
        throw Invalid("asset path is not a canonical relative path in an allowed folder", .pathUnsafe)
      }
      // Names that some file systems treat as the same must be distinct here on every platform.
      // Bytes, because Swift `String` equality would hide the difference from this code.
      let key = Array(path.decomposedStringWithCanonicalMapping.lowercased().utf8)
      let parents = key.indices.filter { key[$0] == UInt8(ascii: "/") }.map { Array(key[..<$0]) }
      if directories.contains(key) || parents.contains(where: files.contains) || !files.insert(key).inserted {
        throw Invalid("asset paths collide")
      }
      directories.formUnion(parents)

      let size = try positiveInteger(asset, "size", "asset.size")
      if size > maxSafeInteger - total { throw Invalid("total size is too large") }
      total += size
      result.append(AssetEntry(relativePath: path, sha256Hex: try sha256(asset, "asset.sha256"), sizeBytes: size))
    }
    return result
  }

  private static func string(_ obj: [[UInt8]: JsonValue], _ key: String, _ name: String) throws -> String {
    guard case let .str(value) = obj.member(key) else {
      throw Invalid("\(name) is required and must be a string")
    }
    return value
  }

  /// `[1-9][0-9]*`, at most `maxSafeInteger`.
  private static func positiveInteger(
    _ obj: [[UInt8]: JsonValue],
    _ key: String,
    _ name: String
  ) throws -> Int64 {
    guard case let .num(token) = obj.member(key),
          token.utf8.count <= 16,
          token.utf8.first != UInt8(ascii: "0"),
          token.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
          let value = Int64(token),
          value <= maxSafeInteger
    else {
      throw Invalid("\(name) must be an integer from 1 to 2^53 - 1")
    }
    return value
  }

  private static func sha256(_ obj: [[UInt8]: JsonValue], _ name: String) throws -> String {
    guard let hex = HexUtils.exactSha256Hex(try string(obj, "sha256", name)) else {
      throw Invalid("\(name) is malformed", .malformedHash)
    }
    return hex
  }
}
