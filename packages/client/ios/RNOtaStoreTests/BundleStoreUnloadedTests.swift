import Foundation
import XCTest

@testable import RNOtaStore

/// Changes made through a store whose in-memory state is missing or stale.
/// Mirrors `BundleStoreUnloadedTest.kt`.
final class BundleStoreUnloadedTests: XCTestCase {
  private var otaDir: URL!

  private let onDisk = BundleState(
    installedBinaryVersion: "1.0.0",
    activeSlot: "active",
    pendingSlot: "pending",
    previousSlot: "previous"
  )

  override func setUpWithError() throws {
    otaDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("ota-unloaded-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: otaDir, withIntermediateDirectories: true)
    let writer = makeStore()
    try writer.initialize()
    for slot in ["active", "pending", "previous", "spare"] { try commit(writer, slot) }
    try writer.saveState(onDisk)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: otaDir)
  }

  func testSetPendingSlotKeepsTheOtherPointers() throws {
    try makeStore().setPendingSlot("spare")
    var expected = onDisk
    expected.pendingSlot = "spare"
    XCTAssertEqual(persisted(), expected)
  }

  func testClearPendingSlotKeepsTheOtherPointers() throws {
    try makeStore().clearPendingSlot()
    var expected = onDisk
    expected.pendingSlot = nil
    XCTAssertEqual(persisted(), expected)
  }

  func testSetActiveSlotKeepsTheOtherPointers() throws {
    try makeStore().setActiveSlot("spare")
    var expected = onDisk
    expected.activeSlot = "spare"
    XCTAssertEqual(persisted(), expected)
  }

  func testSetPreviousSlotKeepsTheOtherPointers() throws {
    try makeStore().setPreviousSlot("spare")
    var expected = onDisk
    expected.previousSlot = "spare"
    XCTAssertEqual(persisted(), expected)
  }

  func testDeleteSlotRefusesAReferencedSlot() throws {
    for slot in ["active", "pending", "previous"] {
      XCTAssertThrowsError(try makeStore().deleteSlot(slot)) { error in
        XCTAssertEqual(error as? BundleStoreException, .slotInUse(slot))
      }
      XCTAssertTrue(makeStore().hasCommittedBundle(slot))
    }
  }

  func testGarbageCollectDeletesOnlyUnreferencedSlots() throws {
    XCTAssertEqual(try makeStore().garbageCollect(), ["spare"])
    XCTAssertEqual(persisted(), onDisk)
  }

  func testStaleInstanceDoesNotOverwriteANewerState() throws {
    let stale = makeStore()
    try stale.initialize()
    var newer = onDisk
    newer.activeSlot = "spare"
    newer.previousSlot = "active"
    try makeStore().saveState(newer)

    try stale.setPendingSlot(nil)
    newer.pendingSlot = nil
    XCTAssertEqual(persisted(), newer)
  }

  func testStaleInstanceDoesNotCollectANewlyReferencedSlot() throws {
    let stale = makeStore()
    try stale.initialize()
    var newer = onDisk
    newer.activeSlot = "spare"
    try makeStore().saveState(newer)

    XCTAssertEqual(try stale.garbageCollect(), ["active"])
    XCTAssertTrue(makeStore().hasCommittedBundle("spare"))
  }

  func testUnreadableStateFailsEveryChangeAndLeavesTheDiskAlone() throws {
    let before = try Data(contentsOf: stateFile())
    let unreadable = makeStore(UnreadableState())

    XCTAssertThrowsError(try unreadable.initialize())
    XCTAssertThrowsError(try unreadable.loadState())
    XCTAssertThrowsError(try unreadable.setPendingSlot("spare"))
    XCTAssertThrowsError(try unreadable.setActiveSlot("spare"))
    XCTAssertThrowsError(try unreadable.setPreviousSlot(nil))
    XCTAssertThrowsError(try unreadable.deleteSlot("spare"))
    XCTAssertThrowsError(try unreadable.garbageCollect())

    XCTAssertEqual(try Data(contentsOf: stateFile()), before)
    for slot in ["active", "pending", "previous", "spare"] {
      XCTAssertTrue(makeStore().hasCommittedBundle(slot))
    }
  }

  // MARK: - Helpers

  private func makeStore(_ io: FileIo = RealFileIo()) -> BundleStore {
    BundleStore(
      config: BundleStoreConfig(otaDirectory: otaDir, installedBinaryVersion: "1.0.0", fileIo: io)
    )
  }

  private func commit(_ store: BundleStore, _ slotId: String) throws {
    try store.createSlot(slotId)
    try Data("// \(slotId)".utf8).write(to: store.bundlePath(slotId))
  }

  private func persisted() -> BundleState { makeStore().peekState() }

  private func stateFile() -> URL { otaDir.appendingPathComponent(OtaPaths.stateFileName) }
}

private struct UnreadableState: FileIo {
  private let real = RealFileIo()

  func readData(from file: URL) throws -> Data {
    if file.lastPathComponent == OtaPaths.stateFileName {
      throw CocoaError(.fileReadUnknown)
    }
    return try real.readData(from: file)
  }

  func writeAtomic(target: URL, temporary: URL, bytes: Data) throws {
    try real.writeAtomic(target: target, temporary: temporary, bytes: bytes)
  }

  func fileExists(_ url: URL) -> Bool { real.fileExists(url) }
  func isFile(_ url: URL) -> Bool { real.isFile(url) }
  func isDirectory(_ url: URL) -> Bool { real.isDirectory(url) }
  func createDirectory(_ url: URL) throws { try real.createDirectory(url) }
  func removeItem(_ url: URL) throws { try real.removeItem(url) }
  func listDirectoryNames(_ url: URL) throws -> [String] { try real.listDirectoryNames(url) }
  func moveItem(from: URL, to: URL) throws { try real.moveItem(from: from, to: to) }
}
