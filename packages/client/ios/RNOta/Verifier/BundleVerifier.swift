import Foundation
import CryptoKit

enum VerificationStatus: Equatable {
  case verified
  case rejected
}

enum VerificationFailureReason: Equatable {
  case none
  case bundleMissing
  case bundleUnreadable
  case bundleEmpty
  case sizeMismatch
  case hashMismatch
  case malformedHash
  case signatureInvalid
  case signatureMissing
  case malformedSignature
  case manifestMissing
  case manifestInvalid
  case runtimeMismatch
  case pathUnsafe
  case bundleFilenameMismatch
  /// The signed releaseId is not the release being installed.
  case releaseMismatch
  case internalError
}

struct VerificationRequest: Equatable {
  let bundleFile: URL
  let expectedSha256Hex: String
  let allowedRoot: URL
  let expectedSizeBytes: Int64?
  let manifestFile: URL?
  let detachedSignatureBase64: String?
  let trustedPublicKeys: [Data]
  let runningRuntimeVersion: String?

  init(
    bundleFile: URL,
    expectedSha256Hex: String,
    allowedRoot: URL,
    expectedSizeBytes: Int64? = nil,
    manifestFile: URL? = nil,
    detachedSignatureBase64: String? = nil,
    trustedPublicKeys: [Data] = [],
    runningRuntimeVersion: String? = nil
  ) {
    self.bundleFile = bundleFile
    self.expectedSha256Hex = expectedSha256Hex
    self.allowedRoot = allowedRoot
    self.expectedSizeBytes = expectedSizeBytes
    self.manifestFile = manifestFile
    self.detachedSignatureBase64 = detachedSignatureBase64
    self.trustedPublicKeys = trustedPublicKeys
    self.runningRuntimeVersion = runningRuntimeVersion
  }
}

struct VerificationResult: Equatable {
  let status: VerificationStatus
  let reason: VerificationFailureReason
  let expectedSha256Hex: String?
  let actualSha256Hex: String?
  let bundleSizeBytes: Int64?
  let message: String?

  var isVerified: Bool { status == .verified }

  static func verified(
    expectedSha256Hex: String,
    actualSha256Hex: String,
    bundleSizeBytes: Int64
  ) -> VerificationResult {
    VerificationResult(
      status: .verified,
      reason: .none,
      expectedSha256Hex: expectedSha256Hex,
      actualSha256Hex: actualSha256Hex,
      bundleSizeBytes: bundleSizeBytes,
      message: nil
    )
  }

  static func rejected(
    reason: VerificationFailureReason,
    expectedSha256Hex: String? = nil,
    actualSha256Hex: String? = nil,
    bundleSizeBytes: Int64? = nil,
    message: String? = nil
  ) -> VerificationResult {
    VerificationResult(
      status: .rejected,
      reason: reason,
      expectedSha256Hex: expectedSha256Hex,
      actualSha256Hex: actualSha256Hex,
      bundleSizeBytes: bundleSizeBytes,
      message: message
    )
  }
}

enum HexUtils {
  private static let hexRegex = try! NSRegularExpression(pattern: "^[0-9a-fA-F]{64}$")

  static func normalizeSha256Hex(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
    guard hexRegex.firstMatch(in: trimmed, range: range) != nil else {
      return nil
    }
    return trimmed.lowercased()
  }

  /// For signed manifest values: no surrounding whitespace is tolerated.
  static func exactSha256Hex(_ raw: String) -> String? {
    let digits = "0123456789abcdefABCDEF".utf8
    guard raw.utf8.count == 64, raw.utf8.allSatisfy({ digits.contains($0) }) else { return nil }
    return raw.lowercased()
  }

  static func bytesToHex(_ bytes: Data) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
  }
}

enum PathGuard {
  /// Returns `target` with symlinks resolved if it stays inside `allowedRoot`, else nil.
  /// Callers must read the returned URL, not `target`, so the checked path is the opened one.
  static func resolveUnderRoot(target: URL, allowedRoot: URL) -> URL? {
    let root = allowedRoot.standardizedFileURL.resolvingSymlinksInPath()
    let resolved = target.standardizedFileURL.resolvingSymlinksInPath()
    guard resolved.path == root.path || resolved.path.hasPrefix(root.path + "/") else { return nil }
    return resolved
  }

  /// True for a canonical `/`-separated relative path. Rejects empty, `.` and `..` segments
  /// (so also absolute paths), backslashes and NUL. Names such as `image..old.png` are valid.
  static func isSafeRelativePath(_ path: String) -> Bool {
    let bytes = path.utf8
    if bytes.contains(UInt8(ascii: "\\")) || bytes.contains(0) { return false }
    return bytes.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).allSatisfy {
      !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8)
    }
  }
}

enum Ed25519Verifier {
  static func verify(message: Data, signature: Data, rawPublicKey: Data) -> Bool {
    guard rawPublicKey.count == 32, signature.count == 64 else { return false }
    do {
      let key = try Curve25519.Signing.PublicKey(rawRepresentation: rawPublicKey)
      return key.isValidSignature(signature, for: message)
    } catch {
      return false
    }
  }

  /// Exactly 88 padded base64 characters, optionally surrounded by space / tab / CR / LF.
  static func decodeBase64Signature(_ encoded: String) -> Data? {
    let trimmed = encoded.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
    let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8
    let bytes = trimmed.utf8
    guard bytes.count == 88,
          bytes.prefix(86).allSatisfy({ alphabet.contains($0) }),
          bytes.suffix(2).elementsEqual("==".utf8),
          let data = Data(base64Encoded: trimmed),
          data.count == 64
    else {
      return nil
    }
    return data
  }
}

struct AssetEntry: Equatable {
  let relativePath: String
  let sha256Hex: String
  let sizeBytes: Int64
}

/// Outcome of `BundleVerifier.verifyManifest`.
enum ManifestVerification: Equatable {
  case verified(ParsedManifest)
  case rejected(VerificationFailureReason, String?)
}

/// Security gate for OTA bundles — validation only, never activation.
final class BundleVerifier {
  static let defaultChunkSizeBytes = 64 * 1024

  private let chunkSizeBytes: Int

  init(chunkSizeBytes: Int = BundleVerifier.defaultChunkSizeBytes) {
    self.chunkSizeBytes = chunkSizeBytes
  }

  func verify(_ request: VerificationRequest) -> VerificationResult {
    guard let expectedHash = HexUtils.normalizeSha256Hex(request.expectedSha256Hex) else {
      return .rejected(
        reason: .malformedHash,
        expectedSha256Hex: request.expectedSha256Hex,
        message: "Expected SHA-256 must be 64 hex characters"
      )
    }

    guard let bundleFile = PathGuard.resolveUnderRoot(
      target: request.bundleFile,
      allowedRoot: request.allowedRoot
    ) else {
      return .rejected(
        reason: .pathUnsafe,
        expectedSha256Hex: expectedHash,
        message: "Bundle path is outside allowed root"
      )
    }

    let fm = FileManager.default
    if !fm.fileExists(atPath: bundleFile.path) {
      return .rejected(
        reason: .bundleMissing,
        expectedSha256Hex: expectedHash,
        message: "Bundle file does not exist"
      )
    }

    if !SafeFiles.isRegularFile(bundleFile) {
      return .rejected(
        reason: .bundleUnreadable,
        expectedSha256Hex: expectedHash,
        message: "Bundle path is not a regular file"
      )
    }

    if !fm.isReadableFile(atPath: bundleFile.path) {
      return .rejected(
        reason: .bundleUnreadable,
        expectedSha256Hex: expectedHash,
        message: "Bundle file is not readable"
      )
    }

    let sizeBytes: Int64
    do {
      let attrs = try fm.attributesOfItem(atPath: bundleFile.path)
      sizeBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
    } catch {
      return .rejected(
        reason: .bundleUnreadable,
        expectedSha256Hex: expectedHash,
        message: "Failed to stat bundle file"
      )
    }

    if sizeBytes == 0 {
      return .rejected(
        reason: .bundleEmpty,
        expectedSha256Hex: expectedHash,
        bundleSizeBytes: 0,
        message: "Bundle file is empty"
      )
    }

    if let expectedSize = request.expectedSizeBytes, sizeBytes != expectedSize {
      return .rejected(
        reason: .sizeMismatch,
        expectedSha256Hex: expectedHash,
        bundleSizeBytes: sizeBytes,
        message: "Expected size \(expectedSize) bytes, actual \(sizeBytes) bytes"
      )
    }

    if let manifestResult = verifyManifestChain(
      request: request,
      expectedHash: expectedHash,
      sizeBytes: sizeBytes
    ) {
      return manifestResult
    }

    guard let actualHashBytes = hashFile(at: bundleFile) else {
      return .rejected(
        reason: .bundleUnreadable,
        expectedSha256Hex: expectedHash,
        bundleSizeBytes: sizeBytes,
        message: "Failed to read bundle for hashing"
      )
    }

    let actualHash = HexUtils.bytesToHex(actualHashBytes)
    if !constantTimeHashEquals(expectedHash, actualHash) {
      return .rejected(
        reason: .hashMismatch,
        expectedSha256Hex: expectedHash,
        actualSha256Hex: actualHash,
        bundleSizeBytes: sizeBytes,
        message: "SHA-256 mismatch"
      )
    }

    return .verified(
      expectedSha256Hex: expectedHash,
      actualSha256Hex: actualHash,
      bundleSizeBytes: sizeBytes
    )
  }

  /// Verifies a manifest and its detached signature before anything is downloaded.
  ///
  /// `runtimeVersion` is the running binary's, and `expectedReleaseId` the release being installed.
  func verifyManifest(
    manifestBytes: Data,
    signatureBase64: String?,
    trustedPublicKeys: [Data],
    expectedReleaseId: String,
    runtimeVersion: String
  ) -> ManifestVerification {
    let manifest: ParsedManifest
    switch ManifestCodec.parse(manifestBytes) {
    case let .ok(parsed): manifest = parsed
    case let .err(reason, message): return .rejected(reason, message)
    }

    let encoded = signatureBase64?.trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
    guard !trustedPublicKeys.isEmpty, let encoded, !encoded.isEmpty else {
      return .rejected(.signatureMissing, nil)
    }
    guard let signature = Ed25519Verifier.decodeBase64Signature(encoded) else {
      return .rejected(.malformedSignature, nil)
    }
    guard verifySignatureWithAnyKey(
      message: manifest.signingPayloadBytes,
      signature: signature,
      publicKeys: trustedPublicKeys
    ) else {
      return .rejected(.signatureInvalid, nil)
    }

    guard manifest.releaseId.utf8.elementsEqual(expectedReleaseId.utf8) else {
      return .rejected(.releaseMismatch, nil)
    }
    guard matchesRuntime(manifest.runtimeVersion, runtimeVersion) else {
      return .rejected(.runtimeMismatch, nil)
    }
    return .verified(manifest)
  }

  func verifySlot(
    slotDirectory: URL,
    trustedPublicKeys: [Data],
    allowedRoot: URL,
    runningRuntimeVersion: String? = nil,
    signatureBase64: String? = nil
  ) -> VerificationResult {
    // Everything inside the slot is bounded by the slot itself.
    guard let slot = PathGuard.resolveUnderRoot(target: slotDirectory, allowedRoot: allowedRoot) else {
      return .rejected(
        reason: .pathUnsafe,
        message: "Slot directory is outside allowed root"
      )
    }

    var isDirectory: ObjCBool = false
    let fm = FileManager.default
    if !fm.fileExists(atPath: slot.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
      return .rejected(reason: .bundleMissing, message: "Slot directory does not exist")
    }

    guard let manifestFile = PathGuard.resolveUnderRoot(
      target: slot.appendingPathComponent(OtaPaths.manifestFileName),
      allowedRoot: slot
    ) else {
      return .rejected(reason: .pathUnsafe, message: "manifest.json escapes the slot")
    }
    let (parsed, parseFailure) = parseManifest(manifestFile)
    if let parseFailure { return parseFailure }

    if trustedPublicKeys.isEmpty {
      return .rejected(
        reason: .signatureMissing,
        expectedSha256Hex: parsed!.bundleSha256Hex,
        message: "No trusted public keys configured"
      )
    }

    guard let signatureFile = PathGuard.resolveUnderRoot(
      target: slot.appendingPathComponent("\(OtaPaths.manifestFileName).sig"),
      allowedRoot: slot
    ) else {
      return .rejected(
        reason: .pathUnsafe,
        expectedSha256Hex: parsed!.bundleSha256Hex,
        message: "Detached signature escapes the slot"
      )
    }
    let sigEncoded = signatureBase64 ?? readSignatureSidecar(signatureFile)
    guard let sigEncoded, !sigEncoded.isEmpty else {
      return .rejected(
        reason: .signatureMissing,
        expectedSha256Hex: parsed!.bundleSha256Hex,
        message: "Detached manifest signature is missing"
      )
    }

    guard let signatureBytes = Ed25519Verifier.decodeBase64Signature(sigEncoded) else {
      return .rejected(
        reason: .malformedSignature,
        expectedSha256Hex: parsed!.bundleSha256Hex,
        message: "Detached signature is malformed"
      )
    }

    if !verifySignatureWithAnyKey(
      message: parsed!.signingPayloadBytes,
      signature: signatureBytes,
      publicKeys: trustedPublicKeys
    ) {
      return .rejected(
        reason: .signatureInvalid,
        expectedSha256Hex: parsed!.bundleSha256Hex,
        message: "Ed25519 signature verification failed"
      )
    }

    if let running = runningRuntimeVersion, !matchesRuntime(parsed!.runtimeVersion, running) {
      return .rejected(
        reason: .runtimeMismatch,
        expectedSha256Hex: parsed!.bundleSha256Hex,
        message: "runtimeVersion mismatch: manifest=\(parsed!.runtimeVersion) running=\(running)"
      )
    }

    let bundleFile = slot.appendingPathComponent(OtaPaths.bundleFileName)
    let bundleResult = verify(
      VerificationRequest(
        bundleFile: bundleFile,
        expectedSha256Hex: parsed!.bundleSha256Hex,
        allowedRoot: slot,
        expectedSizeBytes: parsed!.bundleSizeBytes
      )
    )
    if !bundleResult.isVerified {
      return bundleResult
    }

    for asset in parsed!.assets {
      let assetFile = slot.appendingPathComponent(asset.relativePath)
      if PathGuard.resolveUnderRoot(target: assetFile, allowedRoot: slot) == nil {
        return .rejected(
          reason: .pathUnsafe,
          expectedSha256Hex: asset.sha256Hex,
          message: "Asset path escapes slot: \(asset.relativePath)"
        )
      }
      let assetResult = verify(
        VerificationRequest(
          bundleFile: assetFile,
          expectedSha256Hex: asset.sha256Hex,
          allowedRoot: slot,
          expectedSizeBytes: asset.sizeBytes
        )
      )
      if !assetResult.isVerified {
        return VerificationResult(
          status: assetResult.status,
          reason: assetResult.reason,
          expectedSha256Hex: assetResult.expectedSha256Hex,
          actualSha256Hex: assetResult.actualSha256Hex,
          bundleSizeBytes: assetResult.bundleSizeBytes,
          message: "Asset \(asset.relativePath): \(assetResult.message ?? String(describing: assetResult.reason))"
        )
      }
    }

    return bundleResult
  }

  private func parseManifest(_ manifestFile: URL) -> (ParsedManifest?, VerificationResult?) {
    switch ManifestCodec.parse(manifestFile: manifestFile) {
    case let .ok(manifest):
      return (manifest, nil)
    case let .err(reason, message):
      return (nil, .rejected(reason: reason, message: message))
    }
  }

  private func verifyManifestChain(
    request: VerificationRequest,
    expectedHash: String,
    sizeBytes: Int64
  ) -> VerificationResult? {
    let wantsSignedManifest =
      request.manifestFile != nil ||
      request.detachedSignatureBase64 != nil ||
      !request.trustedPublicKeys.isEmpty
    if !wantsSignedManifest { return nil }

    guard let requested = request.manifestFile else {
      return .rejected(
        reason: .manifestMissing,
        expectedSha256Hex: expectedHash,
        bundleSizeBytes: sizeBytes
      )
    }
    guard let manifestFile = PathGuard.resolveUnderRoot(target: requested, allowedRoot: request.allowedRoot),
          let signatureFile = PathGuard.resolveUnderRoot(
            target: manifestFile.deletingLastPathComponent()
              .appendingPathComponent("\(manifestFile.lastPathComponent).sig"),
            allowedRoot: request.allowedRoot
          )
    else {
      return .rejected(
        reason: .pathUnsafe,
        expectedSha256Hex: expectedHash,
        bundleSizeBytes: sizeBytes,
        message: "Manifest or signature path is outside allowed root"
      )
    }

    if !SafeFiles.isRegularFile(manifestFile) {
      return .rejected(
        reason: .manifestMissing,
        expectedSha256Hex: expectedHash,
        bundleSizeBytes: sizeBytes
      )
    }

    let (parsed, parseFailure) = parseManifest(manifestFile)
    if let parseFailure {
      return VerificationResult(
        status: parseFailure.status,
        reason: parseFailure.reason,
        expectedSha256Hex: expectedHash,
        actualSha256Hex: parseFailure.actualSha256Hex,
        bundleSizeBytes: sizeBytes,
        message: parseFailure.message
      )
    }
    let manifest = parsed!

    if !constantTimeHashEquals(expectedHash, manifest.bundleSha256Hex) {
      return .rejected(
        reason: .hashMismatch,
        expectedSha256Hex: expectedHash,
        actualSha256Hex: manifest.bundleSha256Hex,
        bundleSizeBytes: sizeBytes,
        message: "Expected hash does not match signed manifest bundle hash"
      )
    }

    if sizeBytes != manifest.bundleSizeBytes {
      return .rejected(
        reason: .sizeMismatch,
        expectedSha256Hex: expectedHash,
        bundleSizeBytes: sizeBytes,
        message: "Bundle size does not match the signed manifest"
      )
    }

    if request.trustedPublicKeys.isEmpty {
      return .rejected(
        reason: .signatureMissing,
        expectedSha256Hex: expectedHash,
        bundleSizeBytes: sizeBytes
      )
    }

    let sigEncoded = request.detachedSignatureBase64 ?? readSignatureSidecar(signatureFile)
    guard let sigEncoded, !sigEncoded.isEmpty else {
      return .rejected(
        reason: .signatureMissing,
        expectedSha256Hex: expectedHash,
        bundleSizeBytes: sizeBytes
      )
    }

    guard let signatureBytes = Ed25519Verifier.decodeBase64Signature(sigEncoded) else {
      return .rejected(
        reason: .malformedSignature,
        expectedSha256Hex: expectedHash,
        bundleSizeBytes: sizeBytes
      )
    }

    if !verifySignatureWithAnyKey(
      message: manifest.signingPayloadBytes,
      signature: signatureBytes,
      publicKeys: request.trustedPublicKeys
    ) {
      return .rejected(
        reason: .signatureInvalid,
        expectedSha256Hex: expectedHash,
        bundleSizeBytes: sizeBytes
      )
    }

    if let running = request.runningRuntimeVersion, !matchesRuntime(manifest.runtimeVersion, running) {
      return .rejected(
        reason: .runtimeMismatch,
        expectedSha256Hex: expectedHash,
        bundleSizeBytes: sizeBytes,
        message: "runtimeVersion mismatch"
      )
    }

    return nil
  }

  private func hashFile(at url: URL) -> Data? {
    guard let handle = SafeFiles.openRegularFile(url) else { return nil }
    defer { try? handle.close() }

    var hasher = SHA256()
    do {
      while let chunk = try handle.read(upToCount: chunkSizeBytes), !chunk.isEmpty {
        hasher.update(data: chunk)
      }
    } catch {
      return nil
    }
    return Data(hasher.finalize())
  }

  private func readSignatureSidecar(_ signatureFile: URL) -> String? {
    guard let data = SafeFiles.readData(signatureFile) else { return nil }
    let text = String(decoding: data, as: UTF8.self)
      .trimmingCharacters(in: CharacterSet(charactersIn: " \t\r\n"))
    return text.isEmpty ? nil : text
  }

  /// Exact comparison (not canonical equivalence), as on Android.
  private func matchesRuntime(_ manifest: String, _ running: String) -> Bool {
    manifest.utf8.elementsEqual(running.utf8)
  }

  private func verifySignatureWithAnyKey(
    message: Data,
    signature: Data,
    publicKeys: [Data]
  ) -> Bool {
    publicKeys.contains { key in
      Ed25519Verifier.verify(message: message, signature: signature, rawPublicKey: key)
    }
  }

  private func constantTimeHashEquals(_ expected: String, _ actual: String) -> Bool {
    let a = Data(expected.lowercased().utf8)
    let b = Data(actual.lowercased().utf8)
    guard a.count == b.count else { return false }
    return a.withUnsafeBytes { aPtr in
      b.withUnsafeBytes { bPtr in
        timingsafe_bcmp(aPtr.baseAddress, bPtr.baseAddress, a.count) == 0
      }
    }
  }
}

private func timingsafe_bcmp(_ a: UnsafeRawPointer?, _ b: UnsafeRawPointer?, _ len: Int) -> Int32 {
  guard let a, let b else { return 1 }
  var result: UInt8 = 0
  for i in 0..<len {
    result |= a.load(fromByteOffset: i, as: UInt8.self) ^
      b.load(fromByteOffset: i, as: UInt8.self)
  }
  return Int32(result)
}
