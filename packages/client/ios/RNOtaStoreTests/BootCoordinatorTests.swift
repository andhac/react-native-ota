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
    XCTAssertEqual(try makeWatchdog().currentState().bootAttempt, 0)
  }

  func testStagedUpdateIsPromotedAndRecordedBeforeItsPathIsReturned() throws {
    try stage("rel-a")
    let (_, result) = launch()
    assertOta("rel-a", result)
    assertPointers(active: "rel-a", pending: nil, previous: nil)
    XCTAssertEqual(try makeWatchdog().currentStatus(), .pending)
    XCTAssertEqual(try makeWatchdog().currentState().bootSlot, "rel-a")
  }

  func testNotifyAppReadyConfirmsTheLaunchedSlot() throws {
    try stage("rel-a")
    let (coordinator, _) = launch()
    XCTAssertTrue(try coordinator.notifyAppReady())
    XCTAssertEqual(try makeWatchdog().currentStatus(), .confirmed)
    XCTAssertEqual(try makeWatchdog().currentState().confirmedSlot, "rel-a")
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
    XCTAssertEqual(try makeWatchdog().currentStatus(), .pending)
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
    XCTAssertNil(try makeWatchdog().currentState().confirmedSlot)
  }

  func testNewUpdateDoesNotInheritTheFailuresOfTheOneItReplaces() throws {
    try confirm("rel-a")
    try stage("rel-b")
    _ = launch()
    _ = launch()  // rel-b now has one failure.
    try stage("rel-c")

    assertOta("rel-c", launch().1)
    XCTAssertEqual(try makeWatchdog().currentState().consecutiveFailures, 0)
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
    XCTAssertEqual(try makeWatchdog().currentStatus(), .idle)
  }

  func testStoreBinaryUpdateInvalidatesEveryOtaPointer() throws {
    try confirm("rel-a")
    try stage("rel-b")

    assertEmbedded(launch(version: "2.0.0").1)
    XCTAssertEqual(makeStore().peekState(), BundleState(installedBinaryVersion: "2.0.0"))
    XCTAssertNil(try makeWatchdog().currentState().confirmedSlot)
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
    XCTAssertEqual(try makeWatchdog().currentState().bootSlot, "rel-b")
    XCTAssertEqual(try makeWatchdog().currentState().consecutiveFailures, 0)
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

  func testUnreadableBootStateBootsEmbeddedAndKeepsTheCounters() throws {
    try confirm("rel-a")
    try stage("rel-b")
    _ = launch()
    _ = launch()  // rel-b now has one failure.
    let before = try Data(contentsOf: bootFile())

    let (coordinator, result) = launch(watchdogIo: UnreadableBoot())
    assertEmbedded(result)
    XCTAssertFalse(try coordinator.notifyAppReady())
    XCTAssertEqual(try Data(contentsOf: bootFile()), before)

    // The third unconfirmed launch: only possible if the earlier two are still counted.
    assertOta("rel-a", launch().1)
  }

  func testUnreadableBootStateNeitherPromotesNorRunsAConfirmedSlot() throws {
    try confirm("rel-a")
    try stage("rel-b")
    let before = try Data(contentsOf: bootFile())

    assertEmbedded(launch(watchdogIo: UnreadableBoot()).1)

    XCTAssertEqual(try Data(contentsOf: bootFile()), before)
    assertPointers(active: "rel-a", pending: "rel-b", previous: nil)
    XCTAssertEqual(try makeWatchdog().currentState().confirmedSlot, "rel-a")
  }

  func testAnySingleFailedBootStateReadGivesTheEmbeddedBundle() throws {
    try confirm("rel-a")
    try assertEveryFailedReadGivesEmbedded()
    try stage("rel-b")
    try assertEveryFailedReadGivesEmbedded()
  }

  func testUnreadableBootStateFailsEveryWatchdogAndRollbackCall() throws {
    try makeRollbackDue()
    let before = try Data(contentsOf: bootFile())
    let watchdog = makeWatchdog(UnreadableBoot())
    let engine = RollbackEngine(store: makeStore(), watchdog: watchdog)

    XCTAssertThrowsError(try watchdog.beginBoot(slotId: "rel-b"))
    XCTAssertThrowsError(try watchdog.markBootSuccessful())
    XCTAssertThrowsError(try watchdog.beginRollback(targetSlotId: "rel-a"))
    XCTAssertThrowsError(try watchdog.reset())
    XCTAssertThrowsError(try watchdog.reset(forgetConfirmed: true))
    XCTAssertThrowsError(try watchdog.requiresRollback())
    XCTAssertThrowsError(try watchdog.currentStatus())
    XCTAssertThrowsError(try watchdog.currentState())
    XCTAssertThrowsError(try engine.currentRollbackDecision())
    XCTAssertThrowsError(try engine.rollbackIfNeeded())
    XCTAssertThrowsError(try engine.rollbackToPrevious())
    XCTAssertThrowsError(try engine.rollbackToEmbedded())

    XCTAssertEqual(try Data(contentsOf: bootFile()), before)
    assertPointers(active: "rel-b", pending: nil, previous: "rel-a")
  }

  func testNotifyAppReadyDoesNotOverwriteABootStateItCannotRead() throws {
    try stage("rel-a")
    let io = UnreadableBoot(broken: false)
    let (coordinator, _) = launch(watchdogIo: io)
    let before = try Data(contentsOf: bootFile())
    io.broken = true

    XCTAssertThrowsError(try coordinator.notifyAppReady())

    XCTAssertEqual(try Data(contentsOf: bootFile()), before)
  }

  // MARK: - Helpers

  /// Fails the first read of `boot.json`, then the second, and so on until none is left.
  private func assertEveryFailedReadGivesEmbedded() throws {
    var failing = 1
    while true {
      let before = try Data(contentsOf: bootFile())
      let io = UnreadableBoot(onlyRead: failing)
      let result = launch(watchdogIo: io).1
      if io.reads < failing {
        XCTAssertEqual(result.source, .ota)
        break
      }
      assertEmbedded(result)
      XCTAssertEqual(try Data(contentsOf: bootFile()), before, "failed read \(failing)")
      failing += 1
    }
    XCTAssertTrue(failing > 1)
    XCTAssertTrue(try launch().0.notifyAppReady())
  }

  private func bootFile() -> URL { otaDir.appendingPathComponent("boot.json") }

  /// `rel-b` is active, `rel-a` is the fallback and the watchdog requires a rollback.
  private func makeRollbackDue() throws {
    try confirm("rel-a")
    try stage("rel-b")
    _ = launch()
    _ = launch()
    try makeWatchdog().beginBoot(slotId: "rel-b")
    XCTAssertTrue(try makeWatchdog().requiresRollback())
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
    watchdogIo: FileIo = RealFileIo(),
    background: Bool = false
  ) -> (BootCoordinator, BundleResolution) {
    let coordinator = BootCoordinator(
      store: makeStore(storeIo, version: version),
      watchdog: makeWatchdog(watchdogIo)
    )
    return (coordinator, coordinator.prepareLaunch(isBackground: { background }))
  }

  /// Commits a slot and marks it pending, as the Update Manager will.
  // A reload is another prepareLaunch on the coordinator the process already has.

  func testReloadRunsTheStagedSlotAndCountsAnAttemptForIt() throws {
    try confirm("rel-a")
    let (coordinator, _) = try launch()
    XCTAssertTrue(try coordinator.notifyAppReady(launch: coordinator.launchCount))
    try stage("rel-b")
    XCTAssertTrue(try coordinator.requestReload(launch: coordinator.launchCount))

    assertOta("rel-b", coordinator.prepareLaunch())
    XCTAssertEqual(try makeWatchdog().currentState().bootSlot, "rel-b")
    XCTAssertEqual(try makeWatchdog().currentStatus(), .pending)
    assertPointers(active: "rel-b", pending: nil, previous: "rel-a")
  }

  func testReleaseThatCrashesAfterAReloadRollsBack() throws {
    try confirm("rel-a")
    let (coordinator, _) = try launch()
    XCTAssertTrue(try coordinator.notifyAppReady())
    try stage("rel-b")

    // The reload is the first attempt, the start after the crash the second.
    assertOta("rel-b", coordinator.prepareLaunch())
    assertOta("rel-b", try launch().1)

    assertOta("rel-a", try launch().1)
    assertPointers(active: "rel-a", pending: nil, previous: nil)
  }

  func testAnEarlierInstanceCannotConfirmTheReleaseOfALaterOne() throws {
    try confirm("rel-a")
    let (coordinator, _) = try launch()
    let earlier = coordinator.launchCount
    try stage("rel-b")
    _ = coordinator.prepareLaunch()

    XCTAssertFalse(try coordinator.notifyAppReady(launch: earlier))
    XCTAssertEqual(try makeWatchdog().currentStatus(), .pending)
    XCTAssertEqual(try makeWatchdog().currentState().confirmedSlot, "rel-a")
    XCTAssertTrue(try coordinator.notifyAppReady(launch: coordinator.launchCount))
    XCTAssertEqual(try makeWatchdog().currentState().confirmedSlot, "rel-b")
  }

  func testReloadIsGrantedOnlyWhenItWouldRunSomethingElse() throws {
    let (coordinator, _) = try launch()
    XCTAssertFalse(try coordinator.requestReload(launch: coordinator.launchCount))
    try stage("rel-a")
    XCTAssertFalse(try coordinator.requestReload(launch: coordinator.launchCount - 1))
    XCTAssertTrue(try coordinator.requestReload(launch: coordinator.launchCount))
    // A launch that could not promote it would leave it staged: asking again would loop.
    XCTAssertFalse(try coordinator.requestReload(launch: coordinator.launchCount))
    _ = coordinator.prepareLaunch()
    XCTAssertFalse(try coordinator.requestReload(launch: coordinator.launchCount))
    try coordinator.rollbackToEmbedded()
    XCTAssertTrue(try coordinator.requestReload(launch: coordinator.launchCount))
  }

  func testNoReloadBeforeTheHostAskedForABundle() throws {
    try stage("rel-a")
    let coordinator = BootCoordinator(store: makeStore(), watchdog: makeWatchdog())
    XCTAssertFalse(try coordinator.requestReload(launch: 0))
  }

  // A start nobody can see opens no boot attempt.

  func testBackgroundStartLoadsTheStagedBundleAndRecordsNothing() throws {
    try confirm("rel-a")
    try stage("rel-b")
    let before = try makeWatchdog().currentState()

    assertOta("rel-b", launch(background: true).1)

    assertPointers(active: "rel-b", pending: nil, previous: "rel-a")
    XCTAssertEqual(try makeWatchdog().currentState(), before)
  }

  func testBackgroundStartOfTheEmbeddedBundleChangesNothing() throws {
    let (coordinator, result) = launch(background: true)
    assertEmbedded(result)
    coordinator.becameVisible()
    XCTAssertEqual(try makeWatchdog().currentState().bootAttempt, 0)
  }

  func testBackgroundStartsAddNoFailureAndLeaveNoAttemptOpen() throws {
    try confirm("rel-a")
    try stage("rel-b")

    for _ in 0..<5 { assertOta("rel-b", launch(background: true).1) }

    XCTAssertEqual(try makeWatchdog().currentStatus(), .confirmed)
    XCTAssertEqual(try makeWatchdog().currentState().consecutiveFailures, 0)
  }

  func testAnUnconfirmedVisibleStartCountsOnceHoweverManyBackgroundStartsFollow() throws {
    try confirm("rel-a")
    try stage("rel-b")
    _ = launch()
    for _ in 0..<3 { _ = launch(background: true) }
    XCTAssertEqual(try makeWatchdog().currentState().consecutiveFailures, 0)

    _ = launch()

    XCTAssertEqual(try makeWatchdog().currentState().consecutiveFailures, 1)
  }

  func testReleaseThatKeepsFailingVisiblyRollsBackWithBackgroundStartsInBetween() throws {
    try confirm("rel-a")
    try stage("rel-b")
    _ = launch()
    _ = launch(background: true)
    _ = launch()
    _ = launch(background: true)

    assertOta("rel-a", launch().1)

    assertPointers(active: "rel-a", pending: nil, previous: nil)
  }

  func testBackgroundStartMakesARetreatThatIsDue() throws {
    try confirm("rel-a")
    try stage("rel-b")
    _ = launch()
    _ = launch()
    _ = try makeWatchdog().beginBoot(slotId: "rel-b")
    XCTAssertTrue(try makeWatchdog().requiresRollback())

    assertOta("rel-a", launch(background: true).1)

    assertPointers(active: "rel-a", pending: nil, previous: nil)
  }

  func testBackgroundStartThatComesOnScreenIsCountedOnceFromThen() throws {
    try confirm("rel-a")
    try stage("rel-b")
    let attempts = try makeWatchdog().currentState().bootAttempt
    let (coordinator, _) = launch(background: true)

    coordinator.becameVisible()
    coordinator.becameVisible()

    let state = try makeWatchdog().currentState()
    XCTAssertEqual(state.bootAttempt, attempts + 1)
    XCTAssertEqual(state.status, .pending)
    XCTAssertEqual(state.bootSlot, "rel-b")
  }

  func testBackgroundStartThatComesOnScreenAndDiesIsRolledBack() throws {
    try confirm("rel-a")
    try stage("rel-b")
    launch(background: true).0.becameVisible()
    _ = launch()

    assertOta("rel-a", launch().1)
  }

  func testReadyInTheBackgroundConfirmsOnlyOnceTheAppIsSeen() throws {
    try confirm("rel-a")
    try stage("rel-b")
    let (coordinator, _) = launch(background: true)

    XCTAssertFalse(try coordinator.notifyAppReady())
    XCTAssertEqual(try makeWatchdog().currentState().confirmedSlot, "rel-a")
    coordinator.becameVisible()

    XCTAssertEqual(try makeWatchdog().currentStatus(), .confirmed)
    XCTAssertEqual(try makeWatchdog().currentState().confirmedSlot, "rel-b")
  }

  func testBackgroundStartSeenBeforeItIsReadyConfirmsAsUsual() throws {
    try stage("rel-a")
    let (coordinator, _) = launch(background: true)
    coordinator.becameVisible()
    XCTAssertEqual(try makeWatchdog().currentStatus(), .pending)

    XCTAssertTrue(try coordinator.notifyAppReady())

    XCTAssertEqual(try makeWatchdog().currentStatus(), .confirmed)
  }

  func testReadyInTheBackgroundDoesNotClearARetreatThatBecomesDue() throws {
    try confirm("rel-a")
    try stage("rel-b")
    _ = launch()
    _ = launch()
    let (coordinator, _) = launch(background: true)
    XCTAssertFalse(try coordinator.notifyAppReady())

    // Seeing it counts the second failed start, which decides the retreat.
    coordinator.becameVisible()

    XCTAssertEqual(try makeWatchdog().currentStatus(), .rollbackRequired)
  }

  func testBecameVisibleDoesNothingForACountedLaunch() throws {
    try stage("rel-a")
    let (coordinator, _) = launch()
    let state = try makeWatchdog().currentState()

    coordinator.becameVisible()

    XCTAssertEqual(try makeWatchdog().currentState(), state)
  }

  func testBecameVisibleThatCannotReadTheHistoryIsTriedAgain() throws {
    try stage("rel-a")
    let io = UnreadableBoot()
    io.broken = false
    let (coordinator, _) = launch(watchdogIo: io, background: true)

    io.broken = true
    coordinator.becameVisible()
    XCTAssertEqual(try makeWatchdog().currentState().bootAttempt, 0)
    io.broken = false
    coordinator.becameVisible()

    XCTAssertEqual(try makeWatchdog().currentState().bootAttempt, 1)
  }

  func testBecameVisibleAfterARetreatRecordsNothing() throws {
    try confirm("rel-a")
    let (coordinator, _) = launch(background: true)
    try coordinator.rollbackToEmbedded()
    let state = try makeWatchdog().currentState()

    coordinator.becameVisible()

    XCTAssertEqual(try makeWatchdog().currentState(), state)
  }

  func testTheAppComingOnScreenWhileTheQuestionIsAskedIsNotMissed() throws {
    try stage("rel-a")
    let coordinator = BootCoordinator(store: makeStore(), watchdog: makeWatchdog())
    let done = DispatchSemaphore(value: 0)

    _ = coordinator.prepareLaunch {
      // It has to wait for the launch: asked outside the lock it would find nothing to open.
      Thread.detachNewThread {
        coordinator.becameVisible()
        done.signal()
      }
      _ = done.wait(timeout: .now() + 0.2)
      return true
    }
    XCTAssertEqual(done.wait(timeout: .now() + 10), .success)

    XCTAssertEqual(try makeWatchdog().currentState().bootAttempt, 1)
  }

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

/// Fails reads of `boot.json`: all of them while `broken`, or only read number `onlyRead`.
private final class UnreadableBoot: FileIo, @unchecked Sendable {
  var broken: Bool
  private(set) var reads = 0
  private let onlyRead: Int?
  private let real = RealFileIo()

  init(broken: Bool = true, onlyRead: Int? = nil) {
    self.broken = broken
    self.onlyRead = onlyRead
  }

  func readData(from file: URL) throws -> Data {
    if file.lastPathComponent == "boot.json" {
      reads += 1
      if onlyRead.map({ reads == $0 }) ?? broken {
        throw CocoaError(.fileReadUnknown)
      }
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
