import CryptoKit
import Foundation
import XCTest

@testable import RNOtaStore

/// Rejected releases and the sequence mark. Mirrors `ReleaseMemoryTest.kt`.
final class ReleaseMemoryTests: XCTestCase {
  private static let maxSequence: Int64 = 9_007_199_254_740_991
  private static let crashPoints: [AtomicWriteCrashPoint] = [
    .afterTempWrite, .afterTempFsync, .beforeRename, .afterRename,
  ]

  private var root: URL!
  private var otaDir: URL!
  private var folders = 0

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ota-memory-\(UUID().uuidString)", isDirectory: true)
    try reset()
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root)
  }

  func testStateFromSchemaVersion1LoadsWithTheSamePointersAndNoMemory() throws {
    try commit("rel-a")
    try commit("rel-b")
    let written = #"{"schemaVersion":1,"installedBinaryVersion":"1.0.0","activeSlot":"rel-a","pendingSlot":"rel-b","previousSlot":null}"#
    try Data(written.utf8).write(to: stateFile())
    let expected = BundleState(installedBinaryVersion: "1.0.0", activeSlot: "rel-a", pendingSlot: "rel-b")
    var asVersion1 = expected
    asVersion1.schemaVersion = 1

    XCTAssertEqual(makeStore().peekState(), asVersion1)
    XCTAssertEqual(try makeStore().loadState(), expected)
    XCTAssertEqual(makeStore().peekState(), expected)
    XCTAssertTrue(try stateText().hasPrefix(#"{"schemaVersion":2,"#))
  }

  func testUnusableMemoryValuesAreDroppedWithoutLosingPointers() throws {
    try commit("rel-a")
    let written = #"{"schemaVersion":2,"installedBinaryVersion":null,"activeSlot":"rel-a","pendingSlot":null,"#
      + #""previousSlot":null,"highestStagedSequence":-4,"#
      + "\"rejectedReleases\":\"zz,\(hash("a")),,\(hash("A"))\","
      + "\"slotReleases\":\"../x=\(hash("b")),rel-a=nothex,rel-b=\(hash("c")),junk\"}"
    try Data(written.utf8).write(to: stateFile())

    let state = try makeStore().loadState()

    XCTAssertEqual(state.activeSlot, "rel-a")
    XCTAssertNil(state.highestStagedSequence)
    XCTAssertEqual(state.rejectedReleases, [hash("a")])
    XCTAssertEqual(state.slotReleases, ["rel-b": hash("c")])
  }

  func testStagingWritesPointerMarkAndHashInOneWrite() throws {
    try commit("rel-a")
    let io = CrashOnWrite(number: 0, point: .none)

    try makeStore(io).stagePendingRelease("rel-a", sequence: 7, manifestSha256Hex: hash("a"))

    XCTAssertEqual(io.writes, 1)
    assertStaged(makeStore().peekState(), pending: "rel-a", mark: 7, releases: ["rel-a": hash("a")])
  }

  func testStagingRefusesStaleRejectedInUseAndMalformedReleases() throws {
    try confirm("rel-a", 5)
    try commit("rel-b")
    var seeded = makeStore().peekState()
    seeded.rejectedReleases = [hash("d")]
    try makeStore().saveState(seeded)
    let before = try stateText()

    for sequence: Int64 in [1, 5] {
      assertStageFails("rel-b", sequence, hash("b"), with: .staleSequence(sequence, highestStaged: 5))
    }
    assertStageFails("rel-b", 6, hash("d"), with: .releaseRejected("rel-b"))
    assertStageFails("rel-a", 6, hash("b"), with: .slotInUse("rel-a"))
    for sequence: Int64 in [0, -1, Self.maxSequence + 1] {
      assertStageFails("rel-b", sequence, hash("b"), with: .invalidRelease("Sequence is out of range: \(sequence)"))
    }
    for bad in ["", "abc", hash("A"), hash("a") + "\n"] {
      assertStageFails("rel-b", 6, bad, with: .invalidRelease("Manifest hash is not a lowercase SHA-256"))
    }
    assertStageFails("rel-none", 6, hash("b"), with: .slotNotFound("rel-none"))
    XCTAssertEqual(try stateText(), before)

    try makeStore().stagePendingRelease("rel-b", sequence: Self.maxSequence, manifestSha256Hex: hash("b"))
    XCTAssertEqual(makeStore().peekState().highestStagedSequence, Self.maxSequence)
  }

  func testStagingKeepsHashesOnlyForSlotsThatCanStillRun() throws {
    try confirm("rel-a", 1)
    try confirm("rel-b", 2)
    try stage("rel-c", 3)
    try stage("rel-d", 4)

    XCTAssertEqual(
      makeStore().peekState().slotReleases,
      ["rel-a": hashOf("rel-a"), "rel-b": hashOf("rel-b"), "rel-d": hashOf("rel-d")]
    )
  }

  func testKillDuringStagingLeavesEitherTheOldStateOrTheWholeNewOne() throws {
    for point in Self.crashPoints {
      try reset()
      try confirm("rel-a", 1)
      try commit("rel-b")
      let before = makeStore().peekState()

      XCTAssertThrowsError(
        try makeStore(CrashOnWrite(number: 1, point: point))
          .stagePendingRelease("rel-b", sequence: 2, manifestSha256Hex: hashOf("rel-b"))
      ) { XCTAssertTrue($0 is SimulatedCrashError) }

      let after = try makeStore().loadState()
      if point == .afterRename {
        assertStaged(
          after,
          pending: "rel-b",
          mark: 2,
          releases: ["rel-a": hashOf("rel-a"), "rel-b": hashOf("rel-b")]
        )
      } else {
        XCTAssertEqual(after, before)
      }
    }
  }

  func testCrashLoopRecordsTheReleaseAndRefusesItAgain() throws {
    try confirm("rel-a", 1)
    try stage("rel-bad", 2)
    for _ in 0..<3 { _ = launch() }

    let state = makeStore().peekState()
    XCTAssertEqual(state.activeSlot, "rel-a")
    XCTAssertEqual(state.rejectedReleases, [hashOf("rel-bad")])
    XCTAssertEqual(state.highestStagedSequence, 2)

    try commit("rel-bad-again")
    assertStageFails("rel-bad-again", 3, hashOf("rel-bad"), with: .releaseRejected("rel-bad-again"))
    // The way out of a false rollback: publish again, which signs a new sequence and hash.
    try makeStore().stagePendingRelease("rel-bad-again", sequence: 3, manifestSha256Hex: hashOf("rel-bad-again"))
    XCTAssertEqual(makeStore().peekState().pendingSlot, "rel-bad-again")
  }

  func testRollbackNeedsNothingFromTheSlot() throws {
    try confirm("rel-a", 1)
    try condemn("rel-bad", 2)
    try Data("not a manifest".utf8).write(to: slotFile("rel-bad", "manifest.json"))
    try FileManager.default.removeItem(at: slotFile("rel-bad", "assets"))

    _ = launch()

    try assertRolledBack("rel-a", [hashOf("rel-bad")])
  }

  func testRollbackRecordsASlotWhoseBundleIsGone() throws {
    try confirm("rel-a", 1)
    try condemn("rel-bad", 2)
    try FileManager.default.removeItem(at: slotFile("rel-bad", "bundle.hbc"))

    _ = launch()

    try assertRolledBack("rel-a", [hashOf("rel-bad")])
  }

  func testRollbackRecordsEvenWhenThePointersAreAlreadyAtTheTarget() throws {
    try condemn("rel-bad", 1)
    try FileManager.default.removeItem(at: slotFile("rel-bad", "bundle.hbc"))

    _ = launch()

    try assertRolledBack(nil, [hashOf("rel-bad")])
  }

  func testRollbackWithoutARecordedHashStillRollsBack() throws {
    try confirm("rel-a", 1)
    try commit("rel-bad")
    try makeStore().setPendingSlot("rel-bad")
    _ = launch()
    for _ in 0..<2 { _ = try makeWatchdog().beginBoot(slotId: "rel-bad") }

    _ = launch()

    try assertRolledBack("rel-a", [])
  }

  func testRollbackRejectsNothingWhenTheWatchdogNamesNoSlot() throws {
    try confirm("rel-a", 1)
    try confirm("rel-b", 2)
    _ = try makeWatchdog().reset()
    for _ in 0..<3 { _ = try makeWatchdog().beginBoot() }

    try RollbackEngine(store: makeStore(), watchdog: makeWatchdog()).rollbackIfNeeded()

    try assertRolledBack("rel-a", [])
  }

  func testExplicitRetreatRejectsNothingAndKeepsTheMark() throws {
    for toEmbedded in [false, true] {
      try reset()
      try confirm("rel-a", 1)
      try confirm("rel-b", 2)
      let engine = RollbackEngine(store: makeStore(), watchdog: makeWatchdog())

      if toEmbedded {
        try engine.rollbackToEmbedded()
      } else {
        try engine.rollbackToPrevious()
      }

      let state = makeStore().peekState()
      XCTAssertEqual(state.activeSlot, toEmbedded ? nil : "rel-a")
      XCTAssertEqual(state.rejectedReleases, [])
      XCTAssertEqual(state.highestStagedSequence, 2)
      try commit("rel-old")
      assertStageFails("rel-old", 2, hash("e"), with: .staleSequence(2, highestStaged: 2))
    }
  }

  func testExplicitRetreatFromACondemnedReleaseStillRejectsIt() throws {
    try confirm("rel-a", 1)
    try condemn("rel-bad", 2)

    try RollbackEngine(store: makeStore(), watchdog: makeWatchdog()).rollbackToEmbedded()

    XCTAssertEqual(makeStore().peekState().rejectedReleases, [hashOf("rel-bad")])
  }

  func testKillAtEveryRollbackWriteRecordsTheReleaseExactlyOnce() throws {
    // 1: the target, in boot.json. 2: state.json. 3: the watchdog reset, in boot.json.
    for write in 1...3 {
      for point in Self.crashPoints {
        try reset()
        try confirm("rel-a", 1)
        try condemn("rel-bad", 2)
        let io = CrashOnWrite(number: write, point: point)

        XCTAssertThrowsError(
          try RollbackEngine(store: makeStore(io), watchdog: makeWatchdog(io)).rollbackIfNeeded()
        ) { XCTAssertTrue($0 is SimulatedCrashError) }
        _ = launch()
        _ = launch()

        try assertRolledBack("rel-a", [hashOf("rel-bad")])
      }
    }
  }

  func testFullListDropsTheOldestFirst() throws {
    let old = (0..<20).map { String(repeating: "0", count: 62) + String(format: "%02d", $0) }
    try confirm("rel-a", 1)
    try condemn("rel-bad", 2)
    var seeded = makeStore().peekState()
    seeded.rejectedReleases = old
    try makeStore().saveState(seeded)

    _ = launch()

    XCTAssertEqual(makeStore().peekState().rejectedReleases, Array(old.dropFirst()) + [hashOf("rel-bad")])
  }

  func testBinaryUpdateClearsTheMarkAndTheRejectedReleases() throws {
    try confirm("rel-a", 1)
    try condemn("rel-bad", 9)
    _ = launch()
    XCTAssertEqual(makeStore().peekState().highestStagedSequence, 9)

    _ = launch(version: "2.0.0")

    XCTAssertEqual(makeStore().peekState(), BundleState(installedBinaryVersion: "2.0.0"))
    try commit("rel-new")
    try makeStore(version: "2.0.0").stagePendingRelease("rel-new", sequence: 1, manifestSha256Hex: hashOf("rel-bad"))
  }

  private func assertStaged(_ state: BundleState, pending: String, mark: Int64, releases: [String: String]) {
    XCTAssertEqual(state.pendingSlot, pending)
    XCTAssertEqual(state.highestStagedSequence, mark)
    XCTAssertEqual(state.slotReleases, releases)
  }

  private func assertStageFails(
    _ slotId: String,
    _ sequence: Int64,
    _ manifestHash: String,
    with expected: BundleStoreException
  ) {
    XCTAssertThrowsError(
      try makeStore().stagePendingRelease(slotId, sequence: sequence, manifestSha256Hex: manifestHash)
    ) { XCTAssertEqual($0 as? BundleStoreException, expected) }
  }

  private func assertRolledBack(_ active: String?, _ rejected: [String]) throws {
    let state = makeStore().peekState()
    XCTAssertEqual(state.activeSlot, active)
    XCTAssertNil(state.pendingSlot)
    XCTAssertNil(state.previousSlot)
    XCTAssertEqual(state.rejectedReleases, rejected)
    XCTAssertFalse(try makeWatchdog().requiresRollback())
    XCTAssertNil(try makeWatchdog().currentState().rollbackTarget)
  }

  private func reset() throws {
    folders += 1
    otaDir = root.appendingPathComponent("ota-\(folders)", isDirectory: true)
    try FileManager.default.createDirectory(at: otaDir, withIntermediateDirectories: true)
    try makeStore().initialize()
  }

  private func stateFile() -> URL { otaDir.appendingPathComponent(OtaPaths.stateFileName) }

  private func stateText() throws -> String {
    String(decoding: try Data(contentsOf: stateFile()), as: UTF8.self)
  }

  private func slotFile(_ slotId: String, _ name: String) -> URL {
    otaDir.appendingPathComponent("slots/\(slotId)/\(name)")
  }

  private func makeStore(_ io: FileIo = RealFileIo(), version: String = "1.0.0") -> BundleStore {
    BundleStore(config: BundleStoreConfig(otaDirectory: otaDir, installedBinaryVersion: version, fileIo: io))
  }

  private func makeWatchdog(_ io: FileIo = RealFileIo()) -> BootWatchdog {
    BootWatchdog(config: BootWatchdogConfig(otaDirectory: otaDir, maxFailedAttempts: 2, fileIo: io))
  }

  /// One process launch.
  private func launch(version: String = "1.0.0") -> (BootCoordinator, BundleResolution) {
    let coordinator = BootCoordinator(store: makeStore(version: version), watchdog: makeWatchdog())
    return (coordinator, coordinator.prepareLaunch())
  }

  private func commit(_ id: String) throws {
    let slot = try makeStore().createSlot(id)
    try Data([0x01]).write(to: slot.bundleFile)
  }

  private func stage(_ id: String, _ sequence: Int64) throws {
    try commit(id)
    try makeStore().stagePendingRelease(id, sequence: sequence, manifestSha256Hex: hashOf(id))
  }

  private func confirm(_ id: String, _ sequence: Int64) throws {
    try stage(id, sequence)
    XCTAssertTrue(try launch().0.notifyAppReady())
  }

  /// Promotes `id` and lets it fail until the watchdog asks for a rollback.
  private func condemn(_ id: String, _ sequence: Int64) throws {
    try stage(id, sequence)
    _ = launch()
    for _ in 0..<2 { _ = try makeWatchdog().beginBoot(slotId: id) }
    XCTAssertTrue(try makeWatchdog().requiresRollback())
  }

  private func hash(_ digit: Character) -> String { String(repeating: digit, count: 64) }

  /// A distinct, well-formed hash for each slot name.
  private func hashOf(_ id: String) -> String {
    SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
  }
}

/// Dies at `point` of write `number`, counting from 1; other writes go through.
private final class CrashOnWrite: FileIo, @unchecked Sendable {
  private let delegate = RealFileIo()
  private let number: Int
  private let point: AtomicWriteCrashPoint
  private(set) var writes = 0

  init(number: Int, point: AtomicWriteCrashPoint) {
    self.number = number
    self.point = point
  }

  func writeAtomic(target: URL, temporary: URL, bytes: Data) throws {
    writes += 1
    let io: FileIo = writes == number ? ControllableFileIo(crashPoint: point) : delegate
    try io.writeAtomic(target: target, temporary: temporary, bytes: bytes)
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
