import Foundation
import XCTest

@testable import RNOtaStore

/// Each `launch` builds new objects, like a new process. Mirrors `BootCoordinatorTest.kt`.
final class BootCoordinatorTests: XCTestCase {
  private var otaDir: URL!

  override func setUpWithError() throws {
    otaDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("ota-boot-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: otaDir, withIntermediateDirectories: true)
    try makeStore().initialize()
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: otaDir)
  }

  func testNothingStagedBootsEmbeddedAndRecordsNothing() throws {
    let (coordinator, result) = launch()
    assertEmbedded(result)
    XCTAssertFalse(try coordinator.notifyAppReady())
    XCTAssertEqual(makeWatchdog().currentState().bootAttempt, 0)
  }

  func testStagedUpdateIsPromotedAndRecordedBeforeItsPathIsReturned() throws {
    try stage("rel-a")
    let (_, result) = launch()
    assertOta("rel-a", result)
    assertPointers(active: "rel-a", pending: nil, previous: nil)
    XCTAssertEqual(makeWatchdog().currentStatus(), .pending)
    XCTAssertEqual(makeWatchdog().currentState().bootSlot, "rel-a")
  }

  func testNotifyAppReadyConfirmsTheLaunchedSlot() throws {
    try stage("rel-a")
    let (coordinator, _) = launch()
    XCTAssertTrue(try coordinator.notifyAppReady())
    XCTAssertEqual(makeWatchdog().currentStatus(), .confirmed)
    XCTAssertEqual(makeWatchdog().currentState().confirmedSlot, "rel-a")
  }

  func testConfirmedSlotBecomesPreviousOfTheNextUpdate() throws {
    try confirm("rel-a")
    try stage("rel-b")
    assertOta("rel-b", launch().1)
    assertPointers(active: "rel-b", pending: nil, previous: "rel-a")
  }

  func testUnconfirmedSlotNeverBecomesPrevious() throws {
    try confirm("rel-a")
    try stage("rel-b")
    _ = launch()
    try stage("rel-c")
    assertOta("rel-c", launch().1)
    assertPointers(active: "rel-c", pending: nil, previous: "rel-a")
  }

  func testCrashingUpdateRollsBackToTheLastConfirmedSlot() throws {
    try confirm("rel-a")
    try stage("rel-b")
    assertOta("rel-b", launch().1)
    assertOta("rel-b", launch().1)

    let (coordinator, result) = launch()
    assertOta("rel-a", result)
    assertPointers(active: "rel-a", pending: nil, previous: nil)
    XCTAssertEqual(makeWatchdog().currentStatus(), .pending)
    XCTAssertTrue(try coordinator.notifyAppReady())
    assertOta("rel-a", launch().1)
  }

  func testCrashingFirstUpdateRollsBackToEmbedded() throws {
    try stage("rel-a")
    _ = launch()
    _ = launch()
    assertEmbedded(launch().1)
    assertPointers(active: nil, pending: nil, previous: nil)
    assertEmbedded(launch().1)
  }

  func testConfirmedSlotThatStartsCrashingIsNoLongerTrusted() throws {
    try confirm("rel-a")
    _ = launch()
    _ = launch()
    assertEmbedded(launch().1)
    XCTAssertNil(makeWatchdog().currentState().confirmedSlot)
  }

  func testNewUpdateDoesNotInheritTheFailuresOfTheOneItReplaces() throws {
    try confirm("rel-a")
    try stage("rel-b")
    _ = launch()
    _ = launch()  // rel-b now has one failure.
    try stage("rel-c")

    assertOta("rel-c", launch().1)
    XCTAssertEqual(makeWatchdog().currentState().consecutiveFailures, 0)
    assertOta("rel-c", launch().1)
    assertOta("rel-a", launch().1)
  }

  func testStagingTheActiveSlotOnlyClearsPending() throws {
    try confirm("rel-a")
    var state = makeStore().peekState()
    state.pendingSlot = "rel-a"
    try makeStore().saveState(state)
    assertOta("rel-a", launch().1)
    assertPointers(active: "rel-a", pending: nil, previous: nil)
  }

  func testStagingThePreviousSlotDoesNotListItTwice() throws {
    try confirm("rel-a")
    try stage("rel-b")
    _ = launch()
    try setPendingAfterLoad(makeStore(), "rel-a")

    assertOta("rel-a", launch().1)
    assertPointers(active: "rel-a", pending: nil, previous: nil)
  }

  func testExplicitRollbackThenNotifyAppReadyConfirmsNothing() throws {
    try stage("rel-a")
    let (coordinator, _) = launch()
    _ = try RollbackEngine(store: makeStore(), watchdog: makeWatchdog()).rollbackToEmbedded()
    XCTAssertFalse(try coordinator.notifyAppReady())
    XCTAssertEqual(makeWatchdog().currentStatus(), .idle)
  }

  func testStoreBinaryUpdateInvalidatesEveryOtaPointer() throws {
    try confirm("rel-a")
    try stage("rel-b")

    assertEmbedded(launch(version: "2.0.0").1)
    XCTAssertEqual(makeStore().peekState(), BundleState(installedBinaryVersion: "2.0.0"))
    XCTAssertNil(makeWatchdog().currentState().confirmedSlot)
    XCTAssertTrue(makeStore().hasCommittedBundle("rel-a"))
    assertEmbedded(launch(version: "2.0.0").1)
  }

  func testStoreBinaryUpdateThatCannotBePersistedBootsEmbedded() throws {
    try confirm("rel-a")
    let io = ControllableFileIo()
    io.failWriteWithDiskFull = true

    assertEmbedded(launch(version: "2.0.0", storeIo: io).1)
    assertPointers(active: "rel-a", pending: nil, previous: nil)
    assertEmbedded(launch(version: "2.0.0").1)
    assertPointers(active: nil, pending: nil, previous: nil)
  }

  func testPromotionWriteFailureKeepsTheActiveSlotAndTheStagedUpdate() throws {
    try confirm("rel-a")
    try stage("rel-b")
    let io = ControllableFileIo()
    io.failWriteWithDiskFull = true

    assertOta("rel-a", launch(storeIo: io).1)
    assertPointers(active: "rel-a", pending: "rel-b", previous: nil)
    assertOta("rel-b", launch().1)
    assertPointers(active: "rel-b", pending: nil, previous: "rel-a")
  }

  func testCrashAfterPromotionRenameStillRecordsTheNewSlot() throws {
    try confirm("rel-a")
    try stage("rel-b")
    let io = ControllableFileIo()
    io.crashPoint = .afterRename

    assertOta("rel-b", launch(storeIo: io).1)
    XCTAssertEqual(makeWatchdog().currentState().bootSlot, "rel-b")
    XCTAssertEqual(makeWatchdog().currentState().consecutiveFailures, 0)
  }

  func testRollbackWriteFailureBootsEmbeddedNotTheBadSlot() throws {
    try confirm("rel-a")
    try stage("rel-b")
    _ = launch()
    _ = launch()
    let io = ControllableFileIo()
    io.failWriteWithDiskFull = true

    assertEmbedded(launch(storeIo: io).1)
    assertOta("rel-a", launch().1)
  }

  func testAttemptThatCannotBeRecordedBlocksAnUnconfirmedSlot() throws {
    try stage("rel-a")
    let io = ControllableFileIo()
    io.failWriteWithDiskFull = true

    let (coordinator, result) = launch(watchdogIo: io)
    assertEmbedded(result)
    XCTAssertFalse(try coordinator.notifyAppReady())
  }

  func testAttemptThatCannotBeRecordedStillRunsAConfirmedSlot() throws {
    try confirm("rel-a")
    let io = ControllableFileIo()
    io.failWriteWithDiskFull = true
    assertOta("rel-a", launch(watchdogIo: io).1)
  }

  func testNotifyAppReadyReportsAPersistenceFailure() throws {
    try stage("rel-a")
    let io = ControllableFileIo()
    let (coordinator, _) = launch(watchdogIo: io)
    io.failWriteWithDiskFull = true
    XCTAssertThrowsError(try coordinator.notifyAppReady())
  }

  func testUnreadableStateBootsEmbeddedAndLeavesTheRollbackDue() throws {
    try makeRollbackDue()
    let bootFile = otaDir.appendingPathComponent("boot.json")
    let before = try Data(contentsOf: bootFile)

    let (coordinator, result) = launch(storeIo: UnreadableState())
    assertEmbedded(result)
    XCTAssertFalse(try coordinator.notifyAppReady())
    XCTAssertEqual(try Data(contentsOf: bootFile), before)
    assertPointers(active: "rel-b", pending: nil, previous: "rel-a")

    assertOta("rel-a", launch().1)
    assertPointers(active: "rel-a", pending: nil, previous: nil)
  }

  func testUnreadableStateFailsEveryRollbackCall() throws {
    try makeRollbackDue()
    let bootFile = otaDir.appendingPathComponent("boot.json")
    let before = try Data(contentsOf: bootFile)
    let engine = RollbackEngine(store: makeStore(UnreadableState()), watchdog: makeWatchdog())

    XCTAssertThrowsError(try engine.currentRollbackDecision())
    XCTAssertThrowsError(try engine.canRollback())
    XCTAssertThrowsError(try engine.rollbackIfNeeded())
    XCTAssertThrowsError(try engine.rollbackToPrevious())
    XCTAssertThrowsError(try engine.rollbackToEmbedded())

    XCTAssertEqual(try Data(contentsOf: bootFile), before)
    assertPointers(active: "rel-b", pending: nil, previous: "rel-a")
  }

  // MARK: - Helpers

  /// `rel-b` is active, `rel-a` is the fallback and the watchdog requires a rollback.
  private func makeRollbackDue() throws {
    try confirm("rel-a")
    try stage("rel-b")
    _ = launch()
    _ = launch()
    try makeWatchdog().beginBoot(slotId: "rel-b")
    XCTAssertTrue(makeWatchdog().requiresRollback())
  }

  private func makeStore(_ io: FileIo = RealFileIo(), version: String = "1.0.0") -> BundleStore {
    BundleStore(
      config: BundleStoreConfig(otaDirectory: otaDir, installedBinaryVersion: version, fileIo: io)
    )
  }

  private func makeWatchdog(_ io: FileIo = RealFileIo()) -> BootWatchdog {
    BootWatchdog(config: BootWatchdogConfig(otaDirectory: otaDir, fileIo: io))
  }

  private func launch(
    version: String = "1.0.0",
    storeIo: FileIo = RealFileIo(),
    watchdogIo: FileIo = RealFileIo()
  ) -> (BootCoordinator, BundleResolution) {
    let coordinator = BootCoordinator(
      store: makeStore(storeIo, version: version),
      watchdog: makeWatchdog(watchdogIo)
    )
    return (coordinator, coordinator.prepareLaunch())
  }

  /// Commits a slot and marks it pending, as the Update Manager will.
  private func stage(_ slotId: String) throws {
    let store = makeStore()
    try store.createSlot(slotId)
    try Data("// \(slotId)".utf8).write(to: store.bundlePath(slotId))
    try setPendingAfterLoad(store, slotId)
  }

  private func setPendingAfterLoad(_ store: BundleStore, _ slotId: String) throws {
    try store.loadState()
    try store.setPendingSlot(slotId)
  }

  private func confirm(_ slotId: String) throws {
    try stage(slotId)
    XCTAssertTrue(try launch().0.notifyAppReady())
  }

  private func assertOta(_ slotId: String, _ result: BundleResolution) {
    XCTAssertEqual(result.source, .ota)
    XCTAssertEqual(result.slotId, slotId)
  }

  private func assertEmbedded(_ result: BundleResolution) {
    XCTAssertEqual(result.source, .embedded)
  }

  private func assertPointers(active: String?, pending: String?, previous: String?) {
    let state = makeStore().peekState()
    XCTAssertEqual(state.activeSlot, active)
    XCTAssertEqual(state.pendingSlot, pending)
    XCTAssertEqual(state.previousSlot, previous)
  }
}
