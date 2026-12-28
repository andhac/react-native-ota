import XCTest

@testable import RNOtaStore

/// Mirrors `ReportStoreTest.kt`.
final class ReportStoreTests: XCTestCase {
  private var directory = URL(fileURLWithPath: "/")
  private var file: URL { directory.appendingPathComponent("reports.json") }

  override func setUpWithError() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    directory = root.appendingPathComponent("ota", isDirectory: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
  }

  func testKeepsTheTextExactlyAndDeletesIt() throws {
    let store = ReportStore(directory: directory)
    XCTAssertNil(try store.read())

    XCTAssertTrue(try store.write("{\"q\":\"café 😀\"}"))
    XCTAssertEqual(try ReportStore(directory: directory).read(), "{\"q\":\"café 😀\"}")
    var folder = directory
    folder.removeAllCachedResourceValues()
    XCTAssertEqual(try folder.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

    XCTAssertTrue(try store.write(nil))
    XCTAssertNil(try store.read())
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
  }

  func testSwitchedOffInTheBuildKeepsNothingAndDeletesWhatAnEarlierBuildKept() throws {
    let off = ReportStore(directory: directory, disabled: true)
    XCTAssertFalse(try off.write("{}"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

    _ = try ReportStore(directory: directory).write("kept")
    XCTAssertThrowsError(try off.read())
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

    _ = try ReportStore(directory: directory).write("kept")
    XCTAssertFalse(try off.write("new"))
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    XCTAssertTrue(try off.write(nil))
  }

  func testDeletingWhenThereIsNothingIsNotAFailure() throws {
    XCTAssertTrue(try ReportStore(directory: directory).write(nil))
  }

  func testTooLargeATextIsRefusedAndTheOldOneKept() throws {
    let store = ReportStore(directory: directory)
    XCTAssertTrue(try store.write("kept"))

    XCTAssertFalse(try store.write(String(repeating: "x", count: ReportStore.maxBytes + 1)))

    XCTAssertEqual(try store.read(), "kept")
  }

  func testAFileNobodyHereCouldHaveWrittenReadsAsNothing() throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try Data(repeating: 120, count: ReportStore.maxBytes + 1).write(to: file)

    XCTAssertNil(try ReportStore(directory: directory).read())
  }

  func testAFileThatCannotBeReadIsNotTakenForAnEmptyOne() throws {
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)

    XCTAssertThrowsError(try ReportStore(directory: directory).read())
  }

  func testAFailedWriteLeavesTheOldText() throws {
    XCTAssertTrue(try ReportStore(directory: directory).write("kept"))
    let failing = ReportStore(directory: directory, io: ControllableFileIo(failWriteWithDiskFull: true))

    XCTAssertThrowsError(try failing.write("new"))

    XCTAssertEqual(try failing.read(), "kept")
  }
}
