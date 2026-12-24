import Foundation
import XCTest
@testable import RNOtaStore

final class FileIoTests: XCTestCase {
  private var dir: URL!
  private var target: URL!
  private var temporary: URL!
  private let io = RealFileIo()

  override func setUpWithError() throws {
    dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("rnota-fileio-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    target = dir.appendingPathComponent("state.json")
    temporary = dir.appendingPathComponent("state.json.tmp")
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: dir)
  }

  /// The destination must survive a move that fails. Removing it before moving would
  /// leave neither the old nor the new file (docs/specs/state-json.md, invariant 2).
  func testFailedMoveLeavesDestinationIntact() throws {
    try Data("old".utf8).write(to: target)

    XCTAssertThrowsError(try io.moveItem(from: temporary, to: target))

    XCTAssertTrue(io.isFile(target))
    XCTAssertEqual(try? Data(contentsOf: target), Data("old".utf8))
  }

  func testWriteAtomicReplacesExistingFile() throws {
    try Data("old".utf8).write(to: target)

    try io.writeAtomic(target: target, temporary: temporary, bytes: Data("new".utf8))

    XCTAssertEqual(try Data(contentsOf: target), Data("new".utf8))
    XCTAssertFalse(io.fileExists(temporary))
  }

  func testWriteAtomicCreatesMissingFile() throws {
    try io.writeAtomic(target: target, temporary: temporary, bytes: Data("new".utf8))

    XCTAssertEqual(try Data(contentsOf: target), Data("new".utf8))
    XCTAssertFalse(io.fileExists(temporary))
  }
}
