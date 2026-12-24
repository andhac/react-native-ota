import Foundation
import XCTest

@testable import RNOtaStore

/// Partial persistence failures. Mirrors `RollbackRetryTest.kt`.
final class RollbackRetryTests: XCTestCase {
  private var otaDir: URL!

  override func setUpWithError() throws {
    otaDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("ota-retry-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: otaDir, withIntermediateDirectories: true)
    let store = makeStore()
    try store.initialize()
    try commit(store, "prev-ok")
    try commit(store, "bad-active")
    try store.saveState(BundleState(activeSlot: "bad-active", previousSlot: "prev-ok"))
    let watchdog = makeWatchdog()
    for _ in 0..<3 { _ = try watchdog.beginBoot() }
    XCTAssertTrue(try watchdog.requiresRollback())
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: otaDir)
  }

  func testMarkerWriteFailureChangesNothing() throws {
    let engine = RollbackEngine(store: makeStore(), watchdog: makeWatchdog(FailingWrites(allowed: 0)))
    XCTAssertThrowsError(try engine.rollbackIfNeeded())
    XCTAssertEqual(makeStore().peekState().activeSlot, "bad-active")
    XCTAssertEqual(makeStore().peekState().previousSlot, "prev-ok")
    try assertRetryRestoresPrevious()
  }

  func testStoreWriteFailureKeepsStateAndRetrySucceeds() throws {
    let io = ControllableFileIo()
    let engine = RollbackEngine(store: makeStore(io), watchdog: makeWatchdog())
    io.failWriteWithDiskFull = true
    XCTAssertThrowsError(try engine.rollbackIfNeeded())
    XCTAssertEqual(makeStore().peekState().activeSlot, "bad-active")
    XCTAssertTrue(try makeWatchdog().requiresRollback())
    try assertRetryRestoresPrevious()
  }

  func testCrashAfterStateRenameRetryKeepsRestoredSlot() throws {
    let io = ControllableFileIo()
    let engine = RollbackEngine(store: makeStore(io), watchdog: makeWatchdog())
    io.crashPoint = .afterRename
    XCTAssertThrowsError(try engine.rollbackIfNeeded())
    try assertRetryOnlyAcknowledges("prev-ok")
  }

  func testWatchdogResetFailureRetryKeepsRestoredSlot() throws {
    // First write records the target; the second one is the reset.
    let engine = RollbackEngine(store: makeStore(), watchdog: makeWatchdog(FailingWrites(allowed: 1)))
    XCTAssertThrowsError(try engine.rollbackIfNeeded())
    XCTAssertEqual(makeStore().peekState().activeSlot, "prev-ok")
    XCTAssertNil(makeStore().peekState().previousSlot)
    XCTAssertTrue(try makeWatchdog().requiresRollback())
    try assertRetryOnlyAcknowledges("prev-ok")
  }

  func testWatchdogResetFailureRetrySurvivesAnotherBoot() throws {
    let engine = RollbackEngine(store: makeStore(), watchdog: makeWatchdog(FailingWrites(allowed: 1)))
    XCTAssertThrowsError(try engine.rollbackIfNeeded())
    _ = try makeWatchdog().beginBoot()
    try assertRetryOnlyAcknowledges("prev-ok")
  }

  func testWatchdogResetFailureExplicitRollbackToPreviousRetryDoesNotDemote() throws {
    let engine = RollbackEngine(store: makeStore(), watchdog: makeWatchdog(FailingWrites(allowed: 1)))
    XCTAssertThrowsError(try engine.rollbackToPrevious())
    let retry = try RollbackEngine(store: makeStore(), watchdog: makeWatchdog()).rollbackToPrevious()
    XCTAssertFalse(retry.performed)
    XCTAssertEqual(makeStore().peekState().activeSlot, "prev-ok")
    XCTAssertNil(try makeWatchdog().currentState().rollbackTarget)
  }

  func testMarkBootSuccessfulDropsUnacknowledgedTarget() throws {
    let engine = RollbackEngine(store: makeStore(), watchdog: makeWatchdog(FailingWrites(allowed: 1)))
    XCTAssertThrowsError(try engine.rollbackIfNeeded())
    _ = try makeWatchdog().markBootSuccessful()
    XCTAssertNil(try makeWatchdog().currentState().rollbackTarget)
    XCTAssertEqual(try makeWatchdog().currentStatus(), .confirmed)
  }

  func testUnacknowledgedTargetDoesNotShieldALaterUpdate() throws {
    let engine = RollbackEngine(store: makeStore(), watchdog: makeWatchdog(FailingWrites(allowed: 1)))
    XCTAssertThrowsError(try engine.rollbackIfNeeded())
    let store = makeStore()
    try store.initialize()
    try commit(store, "next-bad")
    try store.saveState(BundleState(activeSlot: "next-bad", previousSlot: "prev-ok"))

    let result = try RollbackEngine(store: makeStore(), watchdog: makeWatchdog()).rollbackIfNeeded()

    XCTAssertTrue(result.performed)
    XCTAssertEqual(makeStore().peekState().activeSlot, "prev-ok")
  }

  private func assertRetryRestoresPrevious() throws {
    let result = try RollbackEngine(store: makeStore(), watchdog: makeWatchdog()).rollbackIfNeeded()
    XCTAssertTrue(result.performed)
    XCTAssertEqual(makeStore().peekState().activeSlot, "prev-ok")
    XCTAssertFalse(try makeWatchdog().requiresRollback())
  }

  /// Relaunch: fresh objects read everything from disk.
  private func assertRetryOnlyAcknowledges(_ restored: String) throws {
    let engine = RollbackEngine(store: makeStore(), watchdog: makeWatchdog())
    XCTAssertEqual(try engine.currentRollbackDecision(), .noAction)
    let result = try engine.rollbackIfNeeded()
    XCTAssertFalse(result.performed)
    XCTAssertEqual(result.reason, .alreadyAtTarget)
    XCTAssertEqual(makeStore().peekState().activeSlot, restored)
    XCTAssertFalse(try makeWatchdog().requiresRollback())
    XCTAssertNil(try makeWatchdog().currentState().rollbackTarget)
    let store = makeStore()
    try store.initialize()
    XCTAssertEqual(store.currentState().activeSlot, restored)
  }

  private func makeStore(_ io: FileIo = RealFileIo()) -> BundleStore {
    BundleStore(config: BundleStoreConfig(otaDirectory: otaDir, fileIo: io))
  }

  private func makeWatchdog(_ io: FileIo = RealFileIo()) -> BootWatchdog {
    BootWatchdog(config: BootWatchdogConfig(otaDirectory: otaDir, maxFailedAttempts: 2, fileIo: io))
  }

  private func commit(_ store: BundleStore, _ id: String) throws {
    let info = try store.createSlot(id)
    try Data([0x01]).write(to: info.bundleFile)
  }
}

/// Lets `allowed` atomic writes through, then reports a full disk.
private final class FailingWrites: FileIo, @unchecked Sendable {
  private let delegate = RealFileIo()
  private var allowed: Int

  init(allowed: Int) { self.allowed = allowed }

  func writeAtomic(target: URL, temporary: URL, bytes: Data) throws {
    if allowed <= 0 { throw BundleStoreException.diskFull }
    allowed -= 1
    try delegate.writeAtomic(target: target, temporary: temporary, bytes: bytes)
  }

  func readData(from file: URL) throws -> Data { try delegate.readData(from: file) }
  func fileExists(_ url: URL) -> Bool { delegate.fileExists(url) }
  func isFile(_ url: URL) -> Bool { delegate.isFile(url) }
  func isDirectory(_ url: URL) -> Bool { delegate.isDirectory(url) }
  func createDirectory(_ url: URL) throws { try delegate.createDirectory(url) }
  func removeItem(_ url: URL) throws { try delegate.removeItem(url) }
  func listDirectoryNames(_ url: URL) throws -> [String] { try delegate.listDirectoryNames(url) }
  func moveItem(from: URL, to: URL) throws { try delegate.moveItem(from: from, to: to) }
}
