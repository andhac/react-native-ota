import CryptoKit
import Foundation
import XCTest

@testable import RNOtaStore

/// Mirrors `ArchiveExtractorTest.kt`.
final class ArchiveExtractorTests: XCTestCase {
  private var root: URL!

  private let fixtures = URL(fileURLWithPath: #filePath)
    .resolvingSymlinksInPath()
    .deletingLastPathComponent() // RNOtaStoreTests
    .deletingLastPathComponent() // ios
    .deletingLastPathComponent() // client
    .deletingLastPathComponent() // packages
    .appendingPathComponent("protocol/fixtures/zip", isDirectory: true)

  override func setUp() {
    super.setUp()
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("rnota-extract-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  }

  override func tearDown() {
    try? FileManager.default.removeItem(at: root)
    super.tearDown()
  }

  private func cases() throws -> [(archive: String, manifest: String, expected: String)] {
    let text = try String(contentsOf: fixtures.appendingPathComponent("cases.txt"), encoding: .utf8)
    return text.split(separator: "\n").filter { !$0.hasPrefix("#") }.map { line in
      let fields = line.split(separator: " ").map(String.init)
      return (fields[0], fields[1], fields[2])
    }
  }

  /// Both platforms must give the same verdict for every file.
  func testSharedCorpus() throws {
    let all = try cases()
    XCTAssertTrue(all.count >= 70)
    for (index, item) in all.enumerated() {
      let parent = root.appendingPathComponent("case\(index)", isDirectory: true)
      try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
      let destination = parent.appendingPathComponent("slot", isDirectory: true)
      let manifest = try manifest(item.manifest)
      let result = ArchiveExtractor.extract(
        archive: fixtures.appendingPathComponent(item.archive),
        manifest: manifest,
        destination: destination
      )
      XCTAssertEqual(result.rawValue, item.expected, item.archive)
      if result == .ok {
        try assertMatches(item.archive, manifest, destination)
      } else {
        let left = try FileManager.default.contentsOfDirectory(atPath: parent.path)
        XCTAssertEqual(left, [], "\(item.archive) left output")
      }
    }
  }

  func testExistingDestinationIsLeftAlone() throws {
    let destination = root.appendingPathComponent("slot", isDirectory: true)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let kept = destination.appendingPathComponent("kept")
    try Data("kept".utf8).write(to: kept)
    XCTAssertEqual(try extract(destination), .destinationExists)
    XCTAssertEqual(try Data(contentsOf: kept), Data("kept".utf8))
  }

  func testTooLittleFreeSpaceWritesNothing() throws {
    let destination = root.appendingPathComponent("slot")
    let total: Int64 = 1
    let config = ExtractionConfig(freeSpaceReserve: 100, freeSpace: { _ in 100 + total })
    XCTAssertEqual(try extract(destination, config), .diskFull)
    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
  }

  func testUnknownFreeSpaceDoesNotBlock() throws {
    let config = ExtractionConfig(freeSpace: { _ in nil })
    XCTAssertEqual(try extract(root.appendingPathComponent("slot"), config), .ok)
  }

  func testTotalSizeOverTheLimitWritesNothing() throws {
    let manifest = try manifest("base.json")
    let total = manifest.bundleSizeBytes + manifest.assets.reduce(0) { $0 + $1.sizeBytes }
    let destination = root.appendingPathComponent("slot")
    XCTAssertEqual(try extract(destination, ExtractionConfig(maxTotalSize: total - 1)), .tooLarge)
    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    XCTAssertEqual(try extract(destination, ExtractionConfig(maxTotalSize: total)), .ok)
  }

  func testMissingOrLinkedArchiveIsAnIoFailure() throws {
    let destination = root.appendingPathComponent("slot")
    let manifest = try manifest("base.json")
    XCTAssertEqual(
      ArchiveExtractor.extract(
        archive: root.appendingPathComponent("missing.zip"),
        manifest: manifest,
        destination: destination
      ),
      .ioFailure
    )
    let link = root.appendingPathComponent("link.zip")
    try FileManager.default.createSymbolicLink(
      at: link,
      withDestinationURL: fixtures.appendingPathComponent("ok-mixed.zip")
    )
    XCTAssertEqual(
      ArchiveExtractor.extract(archive: link, manifest: manifest, destination: destination),
      .ioFailure
    )
    XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
  }

  func testDestinationThatCannotBeCreatedIsAnIoFailure() throws {
    let file = root.appendingPathComponent("file")
    try Data("x".utf8).write(to: file)
    XCTAssertEqual(try extract(file.appendingPathComponent("slot")), .ioFailure)
    XCTAssertEqual(try Data(contentsOf: file), Data("x".utf8))
  }

  private func extract(
    _ destination: URL,
    _ config: ExtractionConfig = ExtractionConfig()
  ) throws -> ExtractionResult {
    ArchiveExtractor.extract(
      archive: fixtures.appendingPathComponent("ok-mixed.zip"),
      manifest: try manifest("base.json"),
      destination: destination,
      config: config
    )
  }

  private func manifest(_ name: String) throws -> ParsedManifest {
    let bytes = try Data(contentsOf: fixtures.appendingPathComponent(name))
    guard case let .ok(parsed) = ManifestCodec.parse(bytes) else {
      throw NSError(domain: "ArchiveExtractorTests", code: 1)
    }
    return parsed
  }

  private func assertMatches(_ label: String, _ manifest: ParsedManifest, _ destination: URL) throws {
    // Some file systems change the Unicode form of a name, so compare names in one form.
    var expected = [OtaPaths.bundleFileName: manifest.bundleSha256Hex]
    for asset in manifest.assets {
      expected[asset.relativePath.precomposedStringWithCanonicalMapping] = asset.sha256Hex
    }
    var actual: [String: String] = [:]
    for path in try FileManager.default.subpathsOfDirectory(atPath: destination.path) {
      let file = destination.appendingPathComponent(path)
      var isDirectory: ObjCBool = false
      _ = FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory)
      if isDirectory.boolValue { continue }
      let digest = SHA256.hash(data: try Data(contentsOf: file))
      actual[path.precomposedStringWithCanonicalMapping] = digest.map { String(format: "%02x", $0) }.joined()
    }
    XCTAssertEqual(actual, expected, label)
  }
}
