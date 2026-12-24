import CryptoKit
import Foundation
import XCTest

@testable import RNOtaStore

/// Mirrors `VerifierHardeningTest.kt` case for case.
final class VerifierHardeningTests: XCTestCase {
  private var base: URL!
  private var root: URL!
  private var slot: URL!
  private var privateKey: Curve25519.Signing.PrivateKey!

  private let verifier = BundleVerifier()
  private let bundleBytes = Data("bundle".utf8)
  private let assetBytes = Data("asset".utf8)
  private var publicKey: Data { privateKey.publicKey.rawRepresentation }

  override func setUpWithError() throws {
    base = FileManager.default.temporaryDirectory
      .appendingPathComponent("ota-hardening-\(UUID().uuidString)", isDirectory: true)
    root = base.appendingPathComponent("ota-root", isDirectory: true)
    slot = root.appendingPathComponent("slots/a", isDirectory: true)
    try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true)
    try bundleBytes.write(to: slot.appendingPathComponent("bundle.hbc"))
    privateKey = Curve25519.Signing.PrivateKey()
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: base)
  }

  func testSchemaVersionMustBeExactlyOne() throws {
    for value in ["\"1\"", "2", "0", "1.0", "-1", "null", "true", "{}"] {
      try writeSigned(manifest(schemaVersion: value))
      XCTAssertEqual(verifySlot().reason, .manifestInvalid, value)
    }
    try writeSigned(manifest(schemaVersion: "1"))
    XCTAssertEqual(verifySlot().reason, VerificationFailureReason.none)
  }

  func testRuntimeVersionWrongTypeRejects() throws {
    try writeSigned(manifest(runtime: "\"runtimeVersion\":2,"))
    XCTAssertEqual(verifySlot().reason, .manifestInvalid)
  }

  func testRuntimeVersionMissingRejects() throws {
    try writeSigned(manifest(runtime: ""))
    XCTAssertEqual(verifySlot().reason, .manifestInvalid)
    XCTAssertEqual(verifySlot(running: nil).reason, .manifestInvalid)
  }

  func testFileSizeDifferingFromTheSignedSizeRejects() throws {
    try makeDirectory(slot.appendingPathComponent("assets"))
    try assetBytes.write(to: slot.appendingPathComponent("assets/icon.png"))
    try writeSigned(manifest(assets: asset("assets/icon.png", size: assetBytes.count + 1)))
    XCTAssertEqual(verifySlot().reason, .sizeMismatch)

    try writeSigned(manifest())
    try (bundleBytes + Data("x".utf8)).write(to: slot.appendingPathComponent("bundle.hbc"))
    XCTAssertEqual(verifySlot().reason, .sizeMismatch)
  }

  func testBundleHashWithSurroundingWhitespaceRejects() throws {
    try writeSigned(manifest(bundleHash: " \(sha256(bundleBytes))"))
    XCTAssertEqual(verifySlot().reason, .malformedHash)
  }

  func testSignatureMustBePaddedBase64() throws {
    try writeSigned(manifest())
    let sidecar = slot.appendingPathComponent("manifest.json.sig")
    let unpadded = try String(contentsOf: sidecar, encoding: .utf8)
      .trimmingCharacters(in: CharacterSet(charactersIn: "=\n"))
    try Data(unpadded.utf8).write(to: sidecar)
    XCTAssertEqual(verifySlot().reason, .malformedSignature)
  }

  func testSignatureBlankSidecarIsMissing() throws {
    try writeSigned(manifest())
    try Data(" \r\n".utf8).write(to: slot.appendingPathComponent("manifest.json.sig"))
    XCTAssertEqual(verifySlot().reason, .signatureMissing)
  }

  func testAssetPathsThatAreNotCanonicalRelativePathsReject() throws {
    let unsafe = [
      "../escape", "assets/../../escape", "assets/..", "/etc/passwd", "..\\\\escape", "assets\\\\icon.png",
      "./assets/icon.png", "assets//icon.png", "assets/", "", "assets/a\\u0000.png",
    ]
    for path in unsafe {
      try writeSigned(manifest(assets: asset(path)))
      XCTAssertEqual(verifySlot().reason, .pathUnsafe, path)
    }
  }

  func testAssetNamesContainingTwoDotsAreValid() throws {
    try makeDirectory(slot.appendingPathComponent("assets"))
    for name in ["image..old.png", "..hidden", "trailing.."] {
      try assetBytes.write(to: slot.appendingPathComponent("assets/\(name)"))
      try writeSigned(manifest(assets: asset("assets/\(name)")))
      XCTAssertEqual(verifySlot().reason, VerificationFailureReason.none, name)
    }
  }

  func testSymlinkedAssetOutsideSlotRejects() throws {
    let outside = base.appendingPathComponent("outside.png")
    try assetBytes.write(to: outside)
    try makeDirectory(slot.appendingPathComponent("assets"))
    try link(slot.appendingPathComponent("assets/icon.png"), to: outside)
    try writeSigned(manifest(assets: asset("assets/icon.png")))
    XCTAssertEqual(verifySlot().reason, .pathUnsafe)
  }

  func testSymlinkedAssetDirectoryOutsideSlotRejects() throws {
    let outside = base.appendingPathComponent("outside-dir", isDirectory: true)
    try makeDirectory(outside)
    try assetBytes.write(to: outside.appendingPathComponent("icon.png"))
    try link(slot.appendingPathComponent("assets"), to: outside)
    try writeSigned(manifest(assets: asset("assets/icon.png")))
    XCTAssertEqual(verifySlot().reason, .pathUnsafe)
  }

  func testSymlinkedBundleIntoSiblingSlotRejects() throws {
    let sibling = root.appendingPathComponent("slots/b", isDirectory: true)
    try makeDirectory(sibling)
    try bundleBytes.write(to: sibling.appendingPathComponent("bundle.hbc"))
    try writeSigned(manifest())
    let bundle = slot.appendingPathComponent("bundle.hbc")
    try FileManager.default.removeItem(at: bundle)
    try link(bundle, to: sibling.appendingPathComponent("bundle.hbc"))
    XCTAssertEqual(verifySlot().reason, .pathUnsafe)
  }

  func testSymlinkedManifestOrSignatureOutsideSlotRejects() throws {
    for name in ["manifest.json", "manifest.json.sig"] {
      try writeSigned(manifest())
      let inside = slot.appendingPathComponent(name)
      let outside = base.appendingPathComponent("outside-\(name)")
      try FileManager.default.moveItem(at: inside, to: outside)
      try link(inside, to: outside)
      XCTAssertEqual(verifySlot().reason, .pathUnsafe, name)
      try FileManager.default.removeItem(at: inside)
    }
  }

  func testSymlinkStayingInsideSlotIsAllowed() throws {
    try makeDirectory(slot.appendingPathComponent("assets"))
    try assetBytes.write(to: slot.appendingPathComponent("assets/real.png"))
    try link(slot.appendingPathComponent("assets/icon.png"), to: slot.appendingPathComponent("assets/real.png"))
    try writeSigned(manifest(assets: asset("assets/icon.png")))
    XCTAssertEqual(verifySlot().reason, VerificationFailureReason.none)
  }

  func testVerifyTrustInputsWithoutManifestRejects() {
    let result = verifier.verify(
      VerificationRequest(
        bundleFile: slot.appendingPathComponent("bundle.hbc"),
        expectedSha256Hex: sha256(bundleBytes),
        allowedRoot: root,
        trustedPublicKeys: [publicKey]
      )
    )
    XCTAssertEqual(result.reason, .manifestMissing)
  }

  func testVerifyManifestWithoutKeysRejects() throws {
    try writeSigned(manifest())
    let result = verifier.verify(request(slot.appendingPathComponent("manifest.json"), keys: []))
    XCTAssertEqual(result.reason, .signatureMissing)
  }

  func testVerifyManifestOutsideRootRejects() throws {
    try writeSigned(manifest())
    let outside = base.appendingPathComponent("manifest.json")
    try Data(manifest().utf8).write(to: outside)
    let result = verifier.verify(request(outside, keys: [publicKey]))
    XCTAssertEqual(result.reason, .pathUnsafe)
  }

  private func request(_ manifestFile: URL, keys: [Data]) -> VerificationRequest {
    VerificationRequest(
      bundleFile: slot.appendingPathComponent("bundle.hbc"),
      expectedSha256Hex: sha256(bundleBytes),
      allowedRoot: root,
      manifestFile: manifestFile,
      trustedPublicKeys: keys
    )
  }

  private func manifest(
    schemaVersion: String = "1",
    runtime: String = "\"runtimeVersion\":\"1.0.0\",",
    bundleHash: String? = nil,
    assets: String = ""
  ) -> String {
    "{\"schemaVersion\":\(schemaVersion),\(runtime)"
      + "\"releaseId\":\"rel-1\",\"sequence\":1,"
      + "\"package\":{\"size\":1,\"sha256\":\"\(sha256(bundleBytes))\"},"
      + "\"bundle\":{\"file\":\"bundle.hbc\",\"sha256\":\"\(bundleHash ?? sha256(bundleBytes))\","
      + "\"size\":\(bundleBytes.count)},"
      + "\"assets\":[\(assets)]}"
  }

  private func asset(_ jsonPath: String, size: Int? = nil) -> String {
    "{\"path\":\"\(jsonPath)\",\"sha256\":\"\(sha256(assetBytes))\",\"size\":\(size ?? assetBytes.count)}"
  }

  /// Signs the canonical form. Manifests that do not parse get a dummy signature.
  private func writeSigned(_ manifest: String) throws {
    let bytes = Data(manifest.utf8)
    try bytes.write(to: slot.appendingPathComponent("manifest.json"))
    let payload = StrictJson.parseObject(bytes).map(CanonicalJson.encode) ?? bytes
    let signature = try privateKey.signature(for: payload)
    try Data((signature.base64EncodedString() + "\n").utf8)
      .write(to: slot.appendingPathComponent("manifest.json.sig"))
  }

  private func verifySlot(running: String? = "1.0.0") -> VerificationResult {
    verifier.verifySlot(
      slotDirectory: slot,
      trustedPublicKeys: [publicKey],
      allowedRoot: root,
      runningRuntimeVersion: running
    )
  }

  private func makeDirectory(_ url: URL) throws {
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
  }

  private func link(_ link: URL, to target: URL) throws {
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
  }

  private func sha256(_ data: Data) -> String {
    HexUtils.bytesToHex(Data(SHA256.hash(data: data)))
  }
}
