import Foundation
import XCTest

@testable import RNOtaStore

/// Golden vectors shared byte for byte with `CanonicalJsonVectorsTest.kt`.
final class CanonicalJsonVectorTests: XCTestCase {
  private let fixtures = URL(fileURLWithPath: #filePath)
    .resolvingSymlinksInPath()
    .deletingLastPathComponent() // RNOtaStoreTests
    .deletingLastPathComponent() // ios
    .deletingLastPathComponent() // client
    .deletingLastPathComponent() // packages
    .appendingPathComponent("protocol/fixtures", isDirectory: true)

  func testValidVectorsEncodeByteForByte() throws {
    for input in try vectors("canonical-json/valid", suffix: ".input.json") {
      let name = input.lastPathComponent
      let expected = try Data(contentsOf: input.deletingLastPathComponent()
        .appendingPathComponent(name.replacingOccurrences(of: ".input.json", with: ".canonical.json")))
      let parsed = try XCTUnwrap(StrictJson.parseObject(try Data(contentsOf: input)), name)
      let encoded = CanonicalJson.encode(parsed)
      XCTAssertEqual(encoded, expected, name)
      // Canonical output is itself valid input and a fixed point.
      let reparsed = try XCTUnwrap(StrictJson.parseObject(encoded), name)
      XCTAssertEqual(CanonicalJson.encode(reparsed), expected, name)
    }
  }

  func testInvalidVectorsAreRejected() throws {
    for input in try vectors("canonical-json/invalid", suffix: ".json") {
      XCTAssertNil(StrictJson.parseObject(try Data(contentsOf: input)), input.lastPathComponent)
    }
  }

  func testSignedSlotFixtureVerifies() throws {
    let source = fixtures.appendingPathComponent("signed-slot", isDirectory: true)
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ota-fixture-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let slots = root.appendingPathComponent("slots", isDirectory: true)
    try FileManager.default.createDirectory(at: slots, withIntermediateDirectories: true)
    let slot = slots.appendingPathComponent("fixture", isDirectory: true)
    try FileManager.default.copyItem(at: source, to: slot)

    let hex = try String(contentsOf: source.appendingPathComponent("public-key.hex"), encoding: .utf8)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    var publicKey = Data()
    var index = hex.startIndex
    while index < hex.endIndex {
      let next = hex.index(index, offsetBy: 2)
      publicKey.append(try XCTUnwrap(UInt8(hex[index..<next], radix: 16)))
      index = next
    }

    let result = BundleVerifier().verifySlot(
      slotDirectory: slot,
      trustedPublicKeys: [publicKey],
      allowedRoot: root,
      runningRuntimeVersion: "0.82.1-hermes"
    )

    XCTAssertEqual(result.reason, VerificationFailureReason.none, result.message ?? "")
  }

  private func vectors(_ directory: String, suffix: String) throws -> [URL] {
    let base = fixtures.appendingPathComponent(directory, isDirectory: true)
    let names = try FileManager.default.contentsOfDirectory(atPath: base.path)
      .filter { $0.hasSuffix(suffix) }
      .sorted()
    XCTAssertFalse(names.isEmpty, "no vectors in \(directory)")
    return names.map { base.appendingPathComponent($0) }
  }
}
