import Foundation
import XCTest

@testable import RNOtaStore

/// Mirrors `OtaBridgeTest.kt`.
final class OtaBridgeTests: XCTestCase {
  private var root: URL!
  private var otaDir: URL!
  private let events = Collected<NSDictionary>()
  private let offer = ReleaseOffer(
    id: "rel-a", manifest: "{\"name\":\"café \\u00e9 😀\"}\r\n", signature: "c2ln",
    packageUrl: "https://cdn.example.com/a.zip"
  )

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ota-bridge-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    otaDir = root.appendingPathComponent("ota", isDirectory: true)
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root)
  }

  func testOtaOffEverythingAnswersAndDoesNothing() throws {
    let bridge = OtaBridge(runtime: { nil }, emit: { [events] in events.add($0 as NSDictionary) })

    XCTAssertEqual(try answer { bridge.install(self.offer, requestId: "1", done: $0) } as NSDictionary,
                   result("NOT_CONFIGURED"))
    XCTAssertEqual(try (answer { bridge.notifyAppReady($0) }).get(), false)
    XCTAssertEqual(try (answer { bridge.rollbackToEmbedded($0) }).get(), false)
    XCTAssertEqual(try (answer { bridge.rollbackToPrevious($0) }).get(), false)
    let current: OtaBridge.Answer? = try answer { bridge.currentRelease($0) }
    XCTAssertNil(current)
    let stored: Result<String?, Error> = try answer { bridge.readReports($0) }
    XCTAssertNil(try stored.get())
    XCTAssertEqual(try (answer { bridge.writeReports("{}", done: $0) }).get(), false)
  }

  func testReportsAreStoredInTheRuntimesDirectory() throws {
    let runtime = try runtime()
    let bridge = OtaBridge(runtime: { runtime }, emit: { _ in })

    XCTAssertEqual(try (answer { bridge.writeReports("{}", done: $0) }).get(), true)

    let stored: Result<String?, Error> = try answer { bridge.readReports($0) }
    XCTAssertEqual(try stored.get(), "{}")
    XCTAssertTrue(FileManager.default.fileExists(atPath: otaDir.appendingPathComponent("reports.json").path))
  }

  func testReportsDisabledInTheBuildCannotBeReadOrStoredAndUpdatesStillAnswer() throws {
    let runtime = try runtime([OtaSettings.disableReports: "true"])
    let bridge = OtaBridge(runtime: { runtime }, emit: { _ in })

    XCTAssertEqual(try (answer { bridge.writeReports("{}", done: $0) }).get(), false)
    let stored: Result<String?, Error> = try answer { bridge.readReports($0) }
    XCTAssertThrowsError(try stored.get())

    XCTAssertFalse(FileManager.default.fileExists(atPath: otaDir.appendingPathComponent("reports.json").path))
    let current: OtaBridge.Answer? = try answer { bridge.currentRelease($0) }
    XCTAssertNotNil(current)
  }

  func testInstallPassesTheOfferOnUnchangedAndReportsTheResult() throws {
    let offers = Collected<ReleaseOffer>()
    let bridge = try bridge { _, received, _, _ in
      offers.add(received)
      return InstallResult(.network, detail: "unavailable", httpStatus: 503)
    }

    let answered: OtaBridge.Answer = try answer { bridge.install(self.offer, requestId: "1", done: $0) }

    XCTAssertEqual(offers.all, [offer])
    XCTAssertEqual(Array(offers.all[0].manifest.utf8), Array(offer.manifest.utf8))
    XCTAssertEqual(answered as NSDictionary, ["code": "NETWORK", "detail": "unavailable", "httpStatus": 503.0])
  }

  func testInstallUsesTheRuntimesInstaller() throws {
    let runtime = try runtime()
    let bridge = OtaBridge(runtime: { runtime }, emit: { _ in })
    var escaping = offer
    escaping.id = "../escape"

    let answered: OtaBridge.Answer = try answer { bridge.install(escaping, requestId: "1", done: $0) }

    XCTAssertEqual(answered["code"] as? String, "INVALID_RELEASE")
  }

  func testProgressCarriesTheRequestIdAndNullsForUnknownByteCounts() throws {
    let bridge = try bridge { _, _, _, onProgress in
      onProgress(InstallProgress(releaseId: "rel-a", phase: .downloading, receivedBytes: 5, totalBytes: 10))
      onProgress(InstallProgress(releaseId: "rel-a", phase: .verifying))
      return InstallResult(.staged)
    }

    let _: OtaBridge.Answer = try answer { bridge.install(self.offer, requestId: "request-7", done: $0) }

    XCTAssertEqual(events.all, [
      ["requestId": "request-7", "releaseId": "rel-a", "phase": "DOWNLOADING", "receivedBytes": 5.0,
       "totalBytes": 10.0],
      ["requestId": "request-7", "releaseId": "rel-a", "phase": "VERIFYING", "receivedBytes": NSNull(),
       "totalBytes": NSNull()],
    ])
  }

  func testCancelBeforeTheInstallRunsIsAlreadyCancelledWhenItStarts() throws {
    var queued: [() -> Void] = []
    let seen = Collected<Bool>()
    let bridge = try bridge(installs: { queued.append($0) }) { _, _, cancellation, _ in
      seen.add(cancellation.isCancelled)
      return InstallResult(.cancelled)
    }
    let answers = Collected<NSDictionary>()

    bridge.install(offer, requestId: "1") { answers.add($0 as NSDictionary) }
    bridge.cancelInstall("1")
    XCTAssertEqual(queued.count, 1)
    queued.first?()

    XCTAssertEqual(seen.all, [true])
    XCTAssertEqual(answers.all.first?["code"] as? String, "CANCELLED")
  }

  func testCancelDuringAnInstallReachesThatInstallOnly() throws {
    let running = DispatchSemaphore(value: 0)
    let cancellations = Collected<(String, DownloadCancellation)>()
    let bridge = try bridge { _, received, cancellation, _ in
      cancellations.add((received.id, cancellation))
      running.signal()
      let cancelled = cancellation.wait(milliseconds: 10_000)
      return InstallResult(cancelled ? .cancelled : .staged)
    }
    let first = Waiting<NSDictionary>()
    let second = Waiting<NSDictionary>()
    bridge.install(offer, requestId: "1") { first.put($0 as NSDictionary) }
    var other = offer
    other.id = "rel-b"
    bridge.install(other, requestId: "2") { second.put($0 as NSDictionary) }
    // Both are running at once: nothing queued the second behind the first.
    XCTAssertTrue(running.wait(timeout: .now() + 10) == .success)
    XCTAssertTrue(running.wait(timeout: .now() + 10) == .success)

    bridge.cancelInstall("unknown")
    bridge.cancelInstall("1")

    XCTAssertEqual(try first.take()["code"] as? String, "CANCELLED")
    XCTAssertEqual(cancellations.all.first { $0.0 == "rel-b" }?.1.isCancelled, false)
    bridge.cancelInstall("2")
    XCTAssertEqual(try second.take()["code"] as? String, "CANCELLED")
  }

  func testReadinessAndRetreatsDoNotWaitForAnInstall() throws {
    try stage("rel-a", 1)
    let runtime = try runtime()
    XCTAssertNotNil(runtime.launchBundleURL())
    let running = DispatchSemaphore(value: 0)
    let finish = DispatchSemaphore(value: 0)
    let bridge = OtaBridge(runtime: { runtime }, emit: { _ in }, runInstall: { _, _, _, _ in
      running.signal()
      finish.wait()
      return InstallResult(.staged)
    })
    let installed = Waiting<NSDictionary>()
    bridge.install(offer, requestId: "1") { installed.put($0 as NSDictionary) }
    XCTAssertTrue(running.wait(timeout: .now() + 10) == .success)

    XCTAssertEqual(try (answer { bridge.notifyAppReady($0) }).get(), true)
    let current: OtaBridge.Answer? = try answer { bridge.currentRelease($0) }
    XCTAssertEqual(current?["running"] as? String, "rel-a")
    XCTAssertEqual(try (answer { bridge.rollbackToPrevious($0) }).get(), true)
    XCTAssertEqual(try (answer { bridge.rollbackToEmbedded($0) }).get(), false)

    XCTAssertTrue(installed.isEmpty)
    finish.signal()
    XCTAssertEqual(try installed.take()["code"] as? String, "STAGED")
  }

  func testCurrentReleaseSaysWhatRunsAndWhatWaits() throws {
    try stage("rel-a", 1)
    let runtime = try runtime()
    let bridge = OtaBridge(runtime: { runtime }, emit: { _ in })
    XCTAssertNotNil(runtime.launchBundleURL())
    try stage("rel-b", 2)

    let current: OtaBridge.Answer? = try answer { bridge.currentRelease($0) }

    XCTAssertEqual(current.map { $0 as NSDictionary },
                   ["running": "rel-a", "pending": "rel-b", "runtimeVersion": "1.0.0", "binaryVersion": "1.0+1"])
  }

  func testAConfirmationThatCannotBeSavedFails() throws {
    try stage("rel-a", 1)
    let runtime = try runtime()
    XCTAssertNotNil(runtime.launchBundleURL())
    // Nothing can be written beside the old boot history.
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: otaDir.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: otaDir.path) }
    let bridge = OtaBridge(runtime: { runtime }, emit: { _ in })

    let answered: Result<Bool, Error> = try answer { bridge.notifyAppReady($0) }

    XCTAssertThrowsError(try answered.get())
  }

  func testInvalidateStopsEventsButNotTheInstall() throws {
    let running = DispatchSemaphore(value: 0)
    let invalidated = DispatchSemaphore(value: 0)
    let bridge = try bridge { _, _, _, onProgress in
      running.signal()
      invalidated.wait()
      onProgress(InstallProgress(releaseId: "rel-a", phase: .staging))
      return InstallResult(.staged)
    }
    let answers = Waiting<NSDictionary>()
    bridge.install(offer, requestId: "1") { answers.put($0 as NSDictionary) }
    XCTAssertTrue(running.wait(timeout: .now() + 10) == .success)

    bridge.invalidate()
    invalidated.signal()

    XCTAssertEqual(try answers.take()["code"] as? String, "STAGED")
    XCTAssertEqual(events.all, [])
  }

  func testCreatingABridgeCleansUpAfterAnInterruptedInstall() throws {
    let runtime = try runtime()
    let leftover = otaDir.appendingPathComponent("staging/rel-old", isDirectory: true)
    try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)

    let bridge = OtaBridge(runtime: { runtime }, emit: { _ in })

    let deadline = Date().addingTimeInterval(10)
    while FileManager.default.fileExists(atPath: leftover.path), Date() < deadline {
      Thread.sleep(forTimeInterval: 0.01)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
    withExtendedLifetime(bridge) {}
  }

  // MARK: - Helpers

  func testApplyUpdateAnswersBeforeItReloads() throws {
    let runtime = try runtime()
    _ = runtime.launchBundleURL()
    let order = Collected<String>()
    let reloaded = expectation(description: "reload")
    let bridge = OtaBridge(runtime: { runtime }, emit: { _ in }, reload: {
      order.add("reload")
      reloaded.fulfill()
    })
    try stage("rel-a", 1)

    bridge.applyUpdate { order.add("answer \((try? $0.get()) == true)") }

    wait(for: [reloaded], timeout: 10)
    XCTAssertEqual(order.all, ["answer true", "reload"])
  }

  func testApplyUpdateDoesNothingWithoutSomethingToApplyOrAWayToReload() throws {
    let runtime = try runtime()
    _ = runtime.launchBundleURL()
    let reloads = Collected<Int>()
    let now: OtaBridge.Executor = { $0() }
    let able = OtaBridge(runtime: { runtime }, emit: { _ in }, control: now, reload: { reloads.add(1) })
    let unable = OtaBridge(runtime: { runtime }, emit: { _ in }, control: now)

    XCTAssertFalse(try answer { able.applyUpdate($0) }.get())
    try stage("rel-a", 1)
    XCTAssertFalse(try answer { unable.applyUpdate($0) }.get())
    XCTAssertEqual(reloads.all, [])
  }

  func testAfterAReloadTheEarlierBridgeNeitherConfirmsNorReloads() throws {
    let runtime = try runtime()
    try stage("rel-a", 1)
    _ = runtime.launchBundleURL()
    let reloads = Collected<Int>()
    let earlier = OtaBridge(runtime: { runtime }, emit: { _ in }, reload: { reloads.add(1) })
    _ = runtime.launchBundleURL()
    let later = OtaBridge(runtime: { runtime }, emit: { _ in })
    try stage("rel-b", 2)

    XCTAssertFalse(try answer { earlier.notifyAppReady($0) }.get())
    XCTAssertFalse(try answer { earlier.applyUpdate($0) }.get())
    XCTAssertTrue(try answer { later.notifyAppReady($0) }.get())
    XCTAssertEqual(reloads.all, [])
  }

  private func bridge(
    installs: OtaBridge.Executor? = nil,
    run: @escaping OtaBridge.RunInstall
  ) throws -> OtaBridge {
    let runtime = try runtime()
    return OtaBridge(
      runtime: { runtime }, emit: { [events] in events.add($0 as NSDictionary) },
      installs: installs, runInstall: run
    )
  }

  private func result(_ code: String) -> NSDictionary {
    ["code": code, "detail": NSNull(), "httpStatus": NSNull()]
  }

  private func answer<T>(_ call: (@escaping (T) -> Void) -> Void) throws -> T {
    let waiting = Waiting<T>()
    call { waiting.put($0) }
    return try waiting.take()
  }

  private func runtime(_ more: [String: Any] = [:]) throws -> OtaRuntime {
    let environment = OtaEnvironment(
      otaDirectory: otaDir,
      binaryVersion: "1.0+1",
      isDebugBuild: false,
      settings: more.merging([
        OtaSettings.publicKeys: String(repeating: "ab", count: 32),
        OtaSettings.runtimeVersion: "1.0.0",
      ]) { extra, _ in extra }
    )
    return try XCTUnwrap(OtaRuntime.create(environment: { environment }, log: { _ in }))
  }

  private func stage(_ id: String, _ sequence: Int64) throws {
    let store = BundleStore(config: BundleStoreConfig(
      otaDirectory: otaDir, installedBinaryVersion: OtaRuntime.storedVersion("1.0+1", "1.0.0")
    ))
    try store.initialize()
    let slot = try store.createSlot(id)
    try Data("bundle \(id)".utf8).write(to: slot.directory.appendingPathComponent("bundle.hbc"))
    try store.stagePendingRelease(id, sequence: sequence, manifestSha256Hex: String(repeating: "0", count: 64))
  }
}

private final class Collected<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [Value] = []

  func add(_ value: Value) {
    lock.lock()
    defer { lock.unlock() }
    values.append(value)
  }

  var all: [Value] {
    lock.lock()
    defer { lock.unlock() }
    return values
  }
}

/// One value handed from another thread.
private final class Waiting<Value>: @unchecked Sendable {
  private struct NoAnswer: Error {}

  private let values = Collected<Value>()
  private let arrived = DispatchSemaphore(value: 0)

  var isEmpty: Bool { values.all.isEmpty }

  func put(_ value: Value) {
    values.add(value)
    arrived.signal()
  }

  func take() throws -> Value {
    guard arrived.wait(timeout: .now() + 10) == .success, let value = values.all.first else { throw NoAnswer() }
    return value
  }
}
