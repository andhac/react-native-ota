import CryptoKit
import Foundation
import XCTest

@testable import RNOtaStore

/// Mirrors `ManifestVerificationTest.kt`.
final class ManifestVerificationTests: XCTestCase {
  private let verifier = BundleVerifier()
  private let privateKey = Curve25519.Signing.PrivateKey()
  private var publicKey: Data { privateKey.publicKey.rawRepresentation }

  private let fixtures = URL(fileURLWithPath: #filePath)
    .resolvingSymlinksInPath()
    .deletingLastPathComponent() // RNOtaStoreTests
    .deletingLastPathComponent() // ios
    .deletingLastPathComponent() // client
    .deletingLastPathComponent() // packages
    .appendingPathComponent("protocol/fixtures/manifest", isDirectory: true)

  /// The same files are accepted and rejected on both platforms.
  func testSharedStructureCases() throws {
    let text = try String(contentsOf: fixtures.appendingPathComponent("cases.txt"), encoding: .utf8)
    let cases = text.split(separator: "\n").filter { !$0.hasPrefix("#") }
    XCTAssertTrue(cases.count >= 30)
    let names: [VerificationFailureReason: String] = [
      .manifestInvalid: "MANIFEST_INVALID",
      .malformedHash: "MALFORMED_HASH",
      .pathUnsafe: "PATH_UNSAFE",
    ]
    for line in cases {
      let fields = line.split(separator: " ").map(String.init)
      let bytes = try Data(contentsOf: fixtures.appendingPathComponent(fields[0]))
      let actual: String
      switch ManifestCodec.parse(bytes) {
      case .ok: actual = "OK"
      case let .err(reason, _): actual = names[reason] ?? String(describing: reason)
      }
      XCTAssertEqual(actual, fields[1], fields[0])
    }
  }

  /// The same value is asserted on Android: it is what the rejected-release list stores.
  func testPayloadHashMatchesAcrossPlatforms() throws {
    let bytes = try Data(contentsOf: fixtures.appendingPathComponent("valid.json"))
    guard case .ok(let manifest) = ManifestCodec.parse(bytes) else { return XCTFail("valid.json must parse") }
    XCTAssertEqual(manifest.payloadSha256Hex, "0cf41d0efa6a81c177e6d46dbcafc0bb22cfb51bb6434a0ec042ed9bf08ba889")
  }

  func testSignedManifestIsAcceptedWithEveryField() throws {
    let text = manifest()
    guard case let .verified(parsed) = try verify(text) else { return XCTFail("rejected") }
    XCTAssertEqual(parsed.releaseId, "rel-1")
    XCTAssertEqual(parsed.sequence, 5)
    XCTAssertEqual(parsed.runtimeVersion, "1.0.0")
    XCTAssertEqual(parsed.packageSizeBytes, 2048)
    XCTAssertEqual(parsed.packageSha256Hex, String(repeating: "a", count: 64))
    XCTAssertEqual(parsed.bundleSizeBytes, 100)
    XCTAssertEqual(parsed.assets.map(\.sizeBytes), [10])
  }

  func testAChangedValueInAnySignedFieldFailsTheSignature() throws {
    let signature = try sign(manifest())
    let changes: [String: String] = [
      "releaseId": manifest(releaseId: "rel-2"),
      "sequence": manifest(sequence: 6),
      "runtimeVersion": manifest(runtimeVersion: "1.0.1"),
      "package.size": manifest(packageSize: 2049),
      "package.sha256": manifest(packageHash: String(repeating: "d", count: 64)),
      "bundle.size": manifest(bundleSize: 101),
      "asset.size": manifest(assetSize: 11),
    ]
    for (field, text) in changes {
      XCTAssertEqual(reason(try verify(text, signature: signature)), .signatureInvalid, field)
    }
  }

  /// A correctly signed manifest from before releaseId, sequence, package and sizes.
  func testSignedManifestInTheOldFormatIsRejected() throws {
    let old = "{\"schemaVersion\":1,\"runtimeVersion\":\"1.0.0\","
      + "\"bundle\":{\"file\":\"bundle.hbc\",\"sha256\":\"\(String(repeating: "b", count: 64))\"}}"
    XCTAssertEqual(reason(try verify(old)), .manifestInvalid)
  }

  func testOtherReleaseOrRuntimeIsRejected() throws {
    let text = manifest()
    XCTAssertEqual(reason(try verify(text, releaseId: "rel-2")), .releaseMismatch)
    XCTAssertEqual(reason(try verify(text, runtime: "2.0.0")), .runtimeMismatch)
  }

  func testMissingOrBadSignatureIsRejected() throws {
    let text = manifest()
    XCTAssertEqual(reason(verify(text, rawSignature: nil, trusted: [publicKey])), .signatureMissing)
    XCTAssertEqual(reason(verify(text, rawSignature: " \n", trusted: [publicKey])), .signatureMissing)
    XCTAssertEqual(reason(verify(text, rawSignature: "nope", trusted: [publicKey])), .malformedSignature)
    XCTAssertEqual(reason(try verify(text, trusted: [])), .signatureMissing)
    let other = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
    XCTAssertEqual(reason(try verify(text, trusted: [other])), .signatureInvalid)
    XCTAssertNil(reason(try verify(text, trusted: [other, publicKey])))
  }

  func testOversizedManifestIsRejected() throws {
    let text = manifest() + String(repeating: " ", count: ManifestCodec.maxManifestBytes)
    XCTAssertEqual(reason(try verify(text)), .manifestInvalid)
  }

  private func manifest(
    releaseId: String = "rel-1",
    sequence: Int = 5,
    runtimeVersion: String = "1.0.0",
    packageSize: Int = 2048,
    packageHash: String = String(repeating: "a", count: 64),
    bundleSize: Int = 100,
    assetSize: Int = 10
  ) -> String {
    "{\"schemaVersion\":1,\"releaseId\":\"\(releaseId)\",\"sequence\":\(sequence),"
      + "\"runtimeVersion\":\"\(runtimeVersion)\","
      + "\"package\":{\"size\":\(packageSize),\"sha256\":\"\(packageHash)\"},"
      + "\"bundle\":{\"file\":\"bundle.hbc\",\"sha256\":\"\(String(repeating: "b", count: 64))\","
      + "\"size\":\(bundleSize)},"
      + "\"assets\":[{\"path\":\"assets/icon.png\",\"sha256\":\"\(String(repeating: "c", count: 64))\","
      + "\"size\":\(assetSize)}]}"
  }

  private func sign(_ manifest: String) throws -> String {
    let root = try XCTUnwrap(StrictJson.parseObject(Data(manifest.utf8)))
    return try privateKey.signature(for: CanonicalJson.encode(root)).base64EncodedString()
  }

  private func verify(
    _ manifest: String,
    signature: String? = nil,
    releaseId: String = "rel-1",
    runtime: String = "1.0.0",
    trusted: [Data]? = nil
  ) throws -> ManifestVerification {
    verifier.verifyManifest(
      manifestBytes: Data(manifest.utf8),
      signatureBase64: try signature ?? sign(manifest),
      trustedPublicKeys: trusted ?? [publicKey],
      expectedReleaseId: releaseId,
      runtimeVersion: runtime
    )
  }

  /// Passes the signature through as given, including none.
  private func verify(_ manifest: String, rawSignature: String?, trusted: [Data]) -> ManifestVerification {
    verifier.verifyManifest(
      manifestBytes: Data(manifest.utf8),
      signatureBase64: rawSignature,
      trustedPublicKeys: trusted,
      expectedReleaseId: "rel-1",
      runtimeVersion: "1.0.0"
    )
  }

  private func reason(_ result: ManifestVerification) -> VerificationFailureReason? {
    guard case let .rejected(reason, _) = result else { return nil }
    return reason
  }
}
