import CryptoKit
import Foundation
import XCTest
import zlib

@testable import RNOtaStore

private let bundleSize = 200_000

/// Mirrors `OtaInstallerTest.kt`.
final class OtaInstallerTests: XCTestCase {
  private let privateKey = Curve25519.Signing.PrivateKey()
  private var publicKey: Data { privateKey.publicKey.rawRepresentation }
  private var server: FaultServer!
  private var root: URL!
  private var otaDir: URL!
  private var folders = 0

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ota-install-\(UUID().uuidString)", isDirectory: true)
    server = FaultServer()
    try reset()
  }

  override func tearDownWithError() throws {
    server.close()
    try? FileManager.default.removeItem(at: root)
  }

  // MARK: - Success

  func testInstallStagesTheReleaseForTheNextLaunch() throws {
    let release = try makeRelease("rel-a", 7)
    let progress = Box<[InstallProgress]>([])
    serve(release)

    let result = installer(World(otaDir)).install(release.offer, onProgress: { event in progress.update { $0.append(event) } })

    XCTAssertEqual(result.code, .staged)
    let state = state()
    XCTAssertEqual(state.pendingSlot, "rel-a")
    XCTAssertNil(state.activeSlot)
    XCTAssertEqual(state.highestStagedSequence, 7)
    XCTAssertEqual(state.slotReleases, ["rel-a": release.payloadHash])
    try assertSlotHolds(release)
    assertNothingLeftOver()

    var phases: [InstallPhase] = []
    for event in progress.value where phases.last != event.phase { phases.append(event.phase) }
    XCTAssertEqual(phases, [.downloading, .verifying, .staging])
    let downloading = progress.value.filter { $0.phase == .downloading }.compactMap(\.receivedBytes)
    XCTAssertEqual(downloading.last, Int64(release.zip.count))
    XCTAssertEqual(downloading, downloading.sorted())
    XCTAssertTrue(progress.value.filter { $0.phase != .downloading }.allSatisfy { $0.receivedBytes == nil })

    let launched = World(otaDir)
    _ = launched.coordinator.prepareLaunch()
    XCTAssertEqual(self.state().activeSlot, "rel-a")
    XCTAssertTrue(try launched.coordinator.notifyAppReady())
  }

  func testOfferingTheSameReleaseAgainIsANoOp() throws {
    let release = try makeRelease("rel-a", 1)
    try install(release)
    server.respond({ _ in FaultServer.Reply(status: 500) })

    XCTAssertEqual(installer(World(otaDir)).install(release.offer).code, .alreadyPending)
    launch()
    XCTAssertEqual(installer(World(otaDir)).install(release.offer).code, .alreadyActive)

    XCTAssertEqual(server.requests.count, 0)
  }

  func testTheOtaDirectoryIsExcludedFromBackup() throws {
    try install(makeRelease("rel-a", 1))

    let values = try URL(fileURLWithPath: otaDir.path, isDirectory: true)
      .resourceValues(forKeys: [.isExcludedFromBackupKey])

    XCTAssertEqual(values.isExcludedFromBackup, true)
  }

  // MARK: - Refusals

  func testEarlyRefusalsMakeNoRequest() throws {
    try confirm(makeRelease("rel-a", 5))
    let next = try makeRelease("rel-b", 6)
    let wrongKey = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation
    let extracted = Int64(next.files.reduce(0) { $0 + $1.1.count })
    var reserved = makeConfig()
    reserved.freeSpaceReserve = 1000
    let needed = Int64(next.zip.count) + extracted + 1000
    let stateBefore = try Data(contentsOf: otaDir.appendingPathComponent("state.json"))

    func config(_ change: (inout InstallerConfig) -> Void) -> InstallerConfig {
      var config = makeConfig()
      change(&config)
      return config
    }
    func offer(_ change: (inout ReleaseOffer) -> Void) -> ReleaseOffer {
      var offer = next.offer
      change(&offer)
      return offer
    }

    let refusals: [Refusal] = [
      Refusal("no keys", .notConfigured, config: config { $0.trustedPublicKeys = [] }),
      Refusal("short key", .notConfigured, config: config { $0.trustedPublicKeys = [Data(count: 5)] }),
      Refusal("no runtime", .notConfigured, config: config { $0.runtimeVersion = " " }),
      Refusal("bad minimum", .notConfigured, config: config { $0.minimumSequence = 0 }),
      Refusal("path as id", .invalidRelease, offer: offer { $0.id = "../x" }),
      Refusal("not a manifest", .invalidRelease, offer: offer { $0.manifest = "{}" }),
      Refusal("another release", .invalidRelease, offer: offer { $0.id = "rel-z" }),
      Refusal("garbage signature", .signatureInvalid, offer: offer { $0.signature = "nope" }),
      Refusal("untrusted key", .signatureInvalid, config: config { $0.trustedPublicKeys = [wrongKey] }),
      Refusal("runtime", .incompatibleRuntime, config: config { $0.runtimeVersion = "2.0.0" }),
      Refusal("old sequence", .staleRelease, offer: try makeRelease("rel-b", 4).offer),
      Refusal("equal sequence", .staleRelease, offer: try makeRelease("rel-b", 5).offer),
      Refusal("below minimum", .staleRelease, config: config { $0.minimumSequence = 7 }),
      Refusal("id in use", .releaseInUse, offer: try makeRelease("rel-a", 9).offer),
      Refusal("package cap", .tooLarge, config: config { $0.maxPackageSize = Int64(next.zip.count) - 1 }),
      Refusal("extracted cap", .tooLarge, config: config { $0.maxExtractedSize = extracted - 1 }),
      Refusal("plain http", .insecureUrl, config: config { $0.allowInsecureHttp = false }),
      Refusal("no space", .insufficientSpace, config: reserved, freeSpace: needed - 1),
    ]
    server.respond({ _ in FaultServer.Reply(status: 500) })

    for refusal in refusals {
      let free = refusal.freeSpace
      let installer = installer(World(otaDir), config: refusal.config, freeSpace: { _ in free })
      let code = installer.install(refusal.offer ?? next.offer).code
      XCTAssertEqual(code, refusal.code, refusal.label)
      XCTAssertEqual(server.requests.count, 0, refusal.label)
      XCTAssertEqual(try Data(contentsOf: otaDir.appendingPathComponent("state.json")), stateBefore, refusal.label)
      assertNothingLeftOver()
    }

    // Exactly enough space, and exactly the minimum sequence, are accepted.
    serve(next)
    reserved.minimumSequence = 6
    let accepting = installer(World(otaDir), config: reserved, freeSpace: { _ in needed })
    XCTAssertEqual(accepting.install(next.offer).code, .staged)
  }

  func testRejectedReleaseIsRefused() throws {
    let release = try makeRelease("rel-a", 3)
    try makeStore().saveState(BundleState(rejectedReleases: [release.payloadHash]))

    XCTAssertEqual(installer(World(otaDir)).install(release.offer).code, .rolledBackRelease)
    XCTAssertEqual(server.requests.count, 0)
  }

  func testDueRollbackIsRefusedBeforeAndDuringAnInstall() throws {
    try confirm(makeRelease("rel-a", 1))
    try condemn(makeRelease("rel-bad", 2))
    server.respond({ _ in FaultServer.Reply(status: 500) })

    XCTAssertEqual(installer(World(otaDir)).install(try makeRelease("rel-c", 3).offer).code, .rollbackPending)
    XCTAssertEqual(server.requests.count, 0)

    // And when it becomes due while the install is running.
    try reset()
    try confirm(makeRelease("rel-a", 1))
    try install(makeRelease("rel-bad", 2))
    launch()
    let next = try makeRelease("rel-c", 3)
    serve(next)
    let world = World(otaDir)
    let failing = installer(world, checkpoint: { step in
      if step == .slotVerified {
        for _ in 0..<2 { _ = try? world.watchdog.beginBoot(slotId: "rel-bad") }
      }
    })

    XCTAssertEqual(failing.install(next.offer).code, .rollbackPending)
    XCTAssertNil(state().pendingSlot)
    XCTAssertEqual(state().highestStagedSequence, 2)
  }

  func testServerFailuresHaveTheirOwnCodes() throws {
    let release = try makeRelease("rel-a", 1)

    server.respond({ _ in FaultServer.Reply(status: 404) })
    let missing = installer(World(otaDir)).install(release.offer)
    XCTAssertEqual(missing.code, .network)
    XCTAssertEqual(missing.httpStatus, 404)

    server.respond({ _ in FaultServer.Reply(headers: ["Content-Type": "text/html"], body: Data("<html>".utf8)) })
    XCTAssertEqual(installer(World(otaDir)).install(release.offer).code, .network)

    for body in [Data(count: release.zip.count), release.zip + Data([0])] {
      server.respond({ _ in FaultServer.Reply(body: body) })
      XCTAssertEqual(installer(World(otaDir)).install(release.offer).code, .packageMismatch)
      assertNothingLeftOver()
    }
    XCTAssertNil(state().pendingSlot)
  }

  func testPackageThatDoesNotMatchItsManifestIsDiscarded() throws {
    let extra = try makeRelease("rel-a", 1, extraInZip: [("assets/extra.bin", Data([1]))])
    // Right names and sizes, wrong contents: only verifySlot can tell.
    let wrongHash = try makeRelease("rel-b", 2, signedBundle: Data(count: bundleSize))

    for release in [extra, wrongHash] {
      serve(release)
      XCTAssertEqual(installer(World(otaDir)).install(release.offer).code, .packageInvalid, release.offer.id)
      assertNothingLeftOver()
      XCTAssertFalse(exists(slot(release.offer.id)))
    }
    XCTAssertNil(state().pendingSlot)
  }

  func testStorageFailuresLeaveNoSlot() throws {
    let release = try makeRelease("rel-a", 1)
    serve(release)

    let unreadable = HookedFileIo()
    unreadable.onRead = { file in
      if file.lastPathComponent == "state.json" { throw CocoaError(.fileReadNoPermission) }
    }
    XCTAssertEqual(installer(World(otaDir, io: unreadable)).install(release.offer).code, .storageError)
    XCTAssertEqual(server.requests.count, 0)

    for name in ["manifest.json", "state.json"] {
      try reset()
      serve(release)
      let full = HookedFileIo()
      full.onWrite = { target, bytes in
        // state.json is also written when nothing is being staged.
        let staging = name != "state.json" || String(decoding: bytes, as: UTF8.self).contains("\"pendingSlot\":\"")
        if target.lastPathComponent == name, staging { throw BundleStoreException.diskFull }
      }

      XCTAssertEqual(installer(World(otaDir, io: full)).install(release.offer).code, .insufficientSpace, name)

      XCTAssertNil(state().pendingSlot)
      XCTAssertFalse(exists(slot("rel-a")))
      XCTAssertEqual(names("staging"), [])
    }
  }

  // MARK: - Cancel, kill, concurrency

  func testCancelWorksUntilTheReleaseIsBeingStaged() throws {
    let release = try makeRelease("rel-a", 1)
    for at in InstallStep.allCases {
      try reset()
      serve(release)
      let cancellation = DownloadCancellation()
      let cancelling = installer(World(otaDir), checkpoint: { if $0 == at { cancellation.cancel() } })

      let result = cancelling.install(release.offer, cancellation: cancellation)

      if at < .committing {
        XCTAssertEqual(result.code, .cancelled, "\(at)")
        XCTAssertNil(state().pendingSlot, "\(at)")
        XCTAssertFalse(exists(slot("rel-a")), "\(at)")
        XCTAssertEqual(names("staging"), [], "\(at)")
      } else {
        XCTAssertEqual(result.code, .staged, "\(at)")
        XCTAssertEqual(state().pendingSlot, "rel-a")
      }
    }
  }

  func testCancelDuringTheDownloadKeepsThePartialForNextTime() throws {
    let release = try makeRelease("rel-a", 1)
    let half = release.zip.count / 2
    server.respond(package(release, sendBytes: half, stall: true))
    let cancellation = DownloadCancellation()

    let result = installer(World(otaDir)).install(release.offer, cancellation: cancellation, onProgress: {
      if $0.phase == .downloading { cancellation.cancel() }
    })

    XCTAssertEqual(result.code, .cancelled)
    XCTAssertTrue(exists(otaDir.appendingPathComponent("downloads/rel-a/package.zip.part")))
    serve(release)
    XCTAssertEqual(installer(World(otaDir)).install(release.offer).code, .staged)
    XCTAssertNotNil(server.requests.first?.headers["range"])
  }

  func testKillAtEveryStepThenTheNextInstallSucceeds() throws {
    let release = try makeRelease("rel-a", 1)
    for at in InstallStep.allCases {
      try reset()
      serve(release)
      let snapshot = Box<URL?>(nil)
      let killed = installer(World(otaDir), checkpoint: { [unowned self] step in
        if step == at { snapshot.value = self.copyOfOtaDirectory() }
      })
      _ = killed.install(release.offer)

      try restart(from: try XCTUnwrap(snapshot.value), release, "\(at)")

      // The package is complete from downloaded on, so it is not fetched again.
      if at >= .downloaded { XCTAssertEqual(server.requests.count, 0, "\(at)") }
    }
  }

  func testKillDuringTheDownloadResumes() throws {
    let release = try makeRelease("rel-a", 1)
    // Half, then a dropped connection, so that there is a moment with half of it on disk.
    server.respond(package(release, sendBytes: release.zip.count / 2), package(release))
    let snapshot = Box<URL?>(nil)
    _ = installer(World(otaDir)).install(release.offer, onProgress: { [unowned self] event in
      if snapshot.value == nil, let received = event.receivedBytes, received > 0, received < release.zip.count {
        snapshot.value = self.copyOfOtaDirectory()
      }
    })

    try restart(from: try XCTUnwrap(snapshot.value), release, "mid-download")

    XCTAssertEqual(server.requests.count, 1)
    XCTAssertTrue(server.requests.first?.headers["range"]?.hasPrefix("bytes=") == true)
  }

  func testSecondRequestIsRefusedWhileOneRuns() throws {
    let release = try makeRelease("rel-a", 1)
    serve(release)
    let second = Box<InstallResult?>(nil)
    let holder = Box<OtaInstaller?>(nil)
    let first = installer(World(otaDir), checkpoint: { [unowned self] step in
      if step == .downloaded {
        self.finishes("second request") { second.value = holder.value?.install(release.offer) }
      }
    })
    holder.value = first

    XCTAssertEqual(first.install(release.offer).code, .staged)
    XCTAssertEqual(second.value?.code, .installInProgress)
    holder.value = nil
  }

  func testRetreatDuringExtractionDoesNotWaitAndNothingIsStaged() throws {
    for toEmbedded in [true, false] {
      try reset()
      try confirm(makeRelease("rel-a", 1))
      try confirm(makeRelease("rel-b", 2))
      let next = try makeRelease("rel-c", 3)
      serve(next)
      let world = World(otaDir)
      let retreated = Box(false)
      let retreating = installer(world, checkpoint: { [unowned self] step in
        guard step == .extracting, !retreated.value else { return }
        retreated.value = true
        self.finishes("retreat") {
          if toEmbedded {
            _ = try? world.coordinator.rollbackToEmbedded()
          } else {
            _ = try? world.coordinator.rollbackToPrevious()
          }
        }
      })

      XCTAssertEqual(retreating.install(next.offer).code, .cancelled)
      XCTAssertEqual(state().activeSlot, toEmbedded ? nil : "rel-a")
      XCTAssertNil(state().pendingSlot)
      XCTAssertEqual(state().highestStagedSequence, 2)

      // The retreat cancelled that install only.
      XCTAssertEqual(retreating.install(next.offer).code, .staged)
    }
  }

  func testLaunchDuringAnInstallDoesNotWaitForIt() throws {
    let release = try makeRelease("rel-a", 1)
    serve(release)
    let world = World(otaDir)
    let launching = installer(world, checkpoint: { [unowned self] step in
      if step == .extracting { self.finishes("launch") { _ = world.coordinator.prepareLaunch() } }
    })

    XCTAssertEqual(launching.install(release.offer).code, .staged)
  }

  func testLaunchDoesNotWaitForSlotsBeingDeleted() throws {
    let release = try makeRelease("rel-a", 1)
    serve(release)
    try FileManager.default.createDirectory(at: slot("leftover"), withIntermediateDirectories: true)
    let io = HookedFileIo()
    let world = World(otaDir, io: io)
    let launches = Box(0)
    io.onRemove = { [unowned self] url in
      guard url.lastPathComponent.hasPrefix(".trash-") else { return }
      self.finishes("launch") { _ = world.coordinator.prepareLaunch() }
      launches.update { $0 += 1 }
    }

    XCTAssertEqual(installer(world).install(release.offer).code, .staged)
    XCTAssertTrue(launches.value > 0)
    io.onRemove = nil
  }

  /// A launch reads the state, then saves the promotion. Staging must not fit in between.
  func testStagingDuringAPromotionIsNotLost() throws {
    try confirm(makeRelease("rel-a", 1))
    try install(makeRelease("rel-b", 2))
    let next = try makeRelease("rel-c", 3)
    serve(next)
    let world = World(otaDir)
    let atCommit = DispatchSemaphore(value: 0)
    let proceed = DispatchSemaphore(value: 0)
    let done = DispatchSemaphore(value: 0)
    let result = Box<InstallResult?>(nil)
    let installing = installer(world, checkpoint: { step in
      if step == .slotVerified {
        atCommit.signal()
        proceed.wait()
      }
    })
    Thread.detachNewThread {
      result.value = installing.install(next.offer)
      done.signal()
    }
    XCTAssertTrue(atCommit.wait(timeout: .now() + 10) == .success)
    world.coordinator.beforePromotionSave = {
      proceed.signal()
      // Long enough for the install to stage, were nothing holding it back.
      if done.wait(timeout: .now() + 1) == .success { done.signal() }
    }

    _ = world.coordinator.prepareLaunch()
    XCTAssertTrue(done.wait(timeout: .now() + 10) == .success)

    XCTAssertEqual(result.value?.code, .staged)
    XCTAssertEqual(state().activeSlot, "rel-b")
    XCTAssertEqual(state().pendingSlot, "rel-c")
    XCTAssertEqual(state().highestStagedSequence, 3)
  }

  // MARK: - Cleanup

  func testUnreferencedSlotWithTheSameIdIsReplaced() throws {
    let release = try makeRelease("rel-a", 1)
    try FileManager.default.createDirectory(at: slot("rel-a"), withIntermediateDirectories: true)
    try Data("half written".utf8).write(to: slot("rel-a").appendingPathComponent("bundle.hbc"))
    try Data("junk".utf8).write(to: slot("rel-a").appendingPathComponent("junk"))

    try install(release)

    try assertSlotHolds(release)
    XCTAssertFalse(exists(slot("rel-a").appendingPathComponent("junk")))
  }

  func testCleanupKeepsEverySlotInUse() throws {
    try confirm(makeRelease("rel-p", 1))
    try confirm(makeRelease("rel-a", 2))
    try install(makeRelease("rel-q", 3))
    try FileManager.default.createDirectory(at: slot("rel-junk"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: slot("..odd"), withIntermediateDirectories: true)
    let next = try makeRelease("rel-r", 4)
    serve(next)
    let duringDownload = Box<[String]>([])

    _ = installer(World(otaDir), checkpoint: { [unowned self] step in
      if step == .downloaded { duringDownload.value = self.names("slots") }
    }).install(next.offer)

    XCTAssertEqual(duringDownload.value, ["rel-a", "rel-p", "rel-q"])
    // rel-q was replaced as the pending release.
    XCTAssertEqual(names("slots"), ["rel-a", "rel-p", "rel-r"])
  }

  func testCleanupKeepsASlotLaunchedInThisProcess() throws {
    try confirm(makeRelease("rel-a", 1))
    let world = World(otaDir)
    _ = world.coordinator.prepareLaunch()
    _ = try world.coordinator.rollbackToEmbedded()
    let next = try makeRelease("rel-b", 2)
    serve(next)

    XCTAssertEqual(installer(world).install(next.offer).code, .staged)
    XCTAssertTrue(exists(slot("rel-a")), "still in use")
    XCTAssertEqual(installer(world).install(try makeRelease("rel-a", 3).offer).code, .releaseInUse)

    // A new process is not reading it.
    try install(makeRelease("rel-c", 4))
    XCTAssertFalse(exists(slot("rel-a")))
  }

  func testStartUpCleanupRemovesLeftovers() throws {
    try install(makeRelease("rel-a", 1))
    let fm = FileManager.default
    try fm.createDirectory(at: otaDir.appendingPathComponent("staging/rel-x/assets"), withIntermediateDirectories: true)
    try fm.createDirectory(at: otaDir.appendingPathComponent("staging/.trash-1"), withIntermediateDirectories: true)
    for id in ["rel-a", "rel-other"] {
      let directory = otaDir.appendingPathComponent("downloads/\(id)")
      try fm.createDirectory(at: directory, withIntermediateDirectories: true)
      try Data("x".utf8).write(to: directory.appendingPathComponent("package.zip"))
    }
    let cleanup = Box<(@Sendable () -> Void)?>(nil)

    let waiting = installer(World(otaDir), background: { cleanup.value = $0 })
    XCTAssertEqual(names("staging"), [".trash-1", "rel-x"])
    cleanup.value?()

    XCTAssertEqual(names("staging"), [])
    XCTAssertEqual(names("downloads"), ["rel-other"])
    cleanup.value = nil
    _ = waiting
  }

  func testStartUpCleanupLeavesARunningInstallAlone() throws {
    let release = try makeRelease("rel-a", 1)
    serve(release)
    let holder = Box<OtaInstaller?>(nil)
    let running = installer(World(otaDir), checkpoint: { [unowned self] step in
      if step == .metadataWritten { self.finishes("cleanup") { holder.value?.cleanUp() } }
    })
    holder.value = running

    XCTAssertEqual(running.install(release.offer).code, .staged)
    holder.value = nil
  }

  // MARK: - Helpers

  private struct Release {
    let offer: ReleaseOffer
    let zip: Data
    let files: [(String, Data)]
    let payloadHash: String
  }

  private struct Refusal {
    let label: String
    let code: InstallCode
    let offer: ReleaseOffer?
    let config: InstallerConfig?
    let freeSpace: Int64?

    init(
      _ label: String,
      _ code: InstallCode,
      offer: ReleaseOffer? = nil,
      config: InstallerConfig? = nil,
      freeSpace: Int64? = nil
    ) {
      self.label = label
      self.code = code
      self.offer = offer
      self.config = config
      self.freeSpace = freeSpace
    }
  }

  /// One process: its own store, watchdog and coordinator over the OTA directory.
  private final class World {
    let store: BundleStore
    let watchdog: BootWatchdog
    let coordinator: BootCoordinator

    init(_ otaDir: URL, io: FileIo = RealFileIo()) {
      store = BundleStore(config: BundleStoreConfig(otaDirectory: otaDir, installedBinaryVersion: "1.0.0", fileIo: io))
      watchdog = BootWatchdog(config: BootWatchdogConfig(otaDirectory: otaDir, maxFailedAttempts: 2, fileIo: io))
      coordinator = BootCoordinator(store: store, watchdog: watchdog)
    }
  }

  private func installer(
    _ world: World,
    config: InstallerConfig? = nil,
    freeSpace: @escaping @Sendable (URL) -> Int64? = { _ in nil },
    background: (@escaping @Sendable () -> Void) -> Void = { _ in },
    checkpoint: @escaping (InstallStep) -> Void = { _ in }
  ) -> OtaInstaller {
    OtaInstaller(
      coordinator: world.coordinator,
      config: config ?? makeConfig(),
      freeSpace: freeSpace,
      tune: { download in
        var tuned = download
        tuned.maxAttempts = 2
        tuned.idleTimeoutMillis = 5_000
        tuned.pause = { _, _ in }
        return tuned
      },
      background: background,
      checkpoint: checkpoint
    )
  }

  private func reset() throws {
    folders += 1
    otaDir = root.appendingPathComponent("ota-\(folders)", isDirectory: true)
    try FileManager.default.createDirectory(at: otaDir, withIntermediateDirectories: true)
    try makeStore().initialize()
  }

  private func makeStore() -> BundleStore {
    BundleStore(config: BundleStoreConfig(otaDirectory: otaDir, installedBinaryVersion: "1.0.0"))
  }

  private func state() -> BundleState { makeStore().peekState() }

  private func slot(_ id: String) -> URL { otaDir.appendingPathComponent("slots/\(id)") }

  private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

  private func names(_ directory: String) -> [String] {
    let path = otaDir.appendingPathComponent(directory).path
    return ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted()
  }

  private func makeConfig() -> InstallerConfig {
    InstallerConfig(trustedPublicKeys: [publicKey], runtimeVersion: "1.0.0", allowInsecureHttp: true)
  }

  /// A complete release whose manifest is signed with this test's key.
  private func makeRelease(
    _ id: String,
    _ sequence: Int64,
    extraInZip: [(String, Data)] = [],
    signedBundle: Data? = nil
  ) throws -> Release {
    var seed = UInt64(id.utf8.reduce(0) { $0 &* 31 &+ Int($1) }) &+ UInt64(sequence)
    func random(_ count: Int) -> Data {
      Data((0..<count).map { _ in
        seed = seed &* 6_364_136_223_846_793_005 &+ 1
        return UInt8(truncatingIfNeeded: seed >> 33)
      })
    }
    let assetPaths = ["assets/img/icon.png", "drawable-mdpi/src_icon.png", "raw/keep.xml"]
    let files = [("bundle.hbc", random(bundleSize))] + assetPaths.map { ($0, random(100)) }
    let zip = makeZip(files + extraInZip)
    let assets = files.dropFirst()
      .map { "{\"path\":\"\($0.0)\",\"sha256\":\"\(sha256($0.1))\",\"size\":100}" }
      .joined(separator: ",")
    let manifest = "{\"schemaVersion\":1,\"releaseId\":\"\(id)\",\"sequence\":\(sequence),"
      + "\"runtimeVersion\":\"1.0.0\","
      + "\"package\":{\"size\":\(zip.count),\"sha256\":\"\(sha256(zip))\"},"
      + "\"bundle\":{\"file\":\"bundle.hbc\",\"sha256\":\"\(sha256(signedBundle ?? files[0].1))\","
      + "\"size\":\(bundleSize)},"
      + "\"assets\":[\(assets)]}"
    let object = try XCTUnwrap(StrictJson.parseObject(Data(manifest.utf8)))
    let signature = try privateKey.signature(for: CanonicalJson.encode(object)).base64EncodedString()
    guard case .ok(let parsed) = ManifestCodec.parse(Data(manifest.utf8)) else {
      throw CocoaError(.coderInvalidValue)
    }
    return Release(
      offer: ReleaseOffer(id: id, manifest: manifest, signature: signature, packageUrl: server.url),
      zip: zip,
      files: files,
      payloadHash: parsed.payloadSha256Hex
    )
  }

  private func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  /// Stored entries with sizes up front, as the package format requires.
  private func makeZip(_ files: [(String, Data)]) -> Data {
    func le16(_ value: Int) -> Data { Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]) }
    func le32(_ value: Int) -> Data { le16(value & 0xFFFF) + le16((value >> 16) & 0xFFFF) }
    var body = Data()
    var central = Data()
    for (name, bytes) in files {
      let nameBytes = Data(name.utf8)
      let crc = bytes.withUnsafeBytes {
        Int(crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(bytes.count)))
      }
      let offset = body.count
      // Version, flags, method, time, date, CRC, both sizes, name and extra lengths.
      let shared = [le16(20), le16(0), le16(0), le16(0), le16(0x21), le32(crc), le32(bytes.count),
                    le32(bytes.count), le16(nameBytes.count), le16(0)].reduce(Data(), +)
      body += le32(0x0403_4b50) + shared + nameBytes + bytes
      // Comment length, disk, internal and external attributes, local header offset.
      let tail = [le16(0), le16(0), le16(0), le32(0), le32(offset)].reduce(Data(), +)
      central += le32(0x0201_4b50) + le16(20) + shared + tail + nameBytes
    }
    let end = [le32(0x0605_4b50), le16(0), le16(0), le16(files.count), le16(files.count), le32(central.count),
               le32(body.count), le16(0)].reduce(Data(), +)
    return body + central + end
  }

  /// Serves the package and forgets earlier requests.
  private func serve(_ release: Release) {
    server.respond(package(release))
  }

  /// The package, honouring `Range`. `sendBytes` cuts the response short.
  private func package(_ release: Release, sendBytes: Int? = nil, stall: Bool = false) -> FaultServer.Handler {
    let body = release.zip
    let etag = "\"\(release.offer.id)\""
    return { seen in
      let from = seen.headers["range"].flatMap { Int($0.dropFirst("bytes=".count).dropLast()) }
      var reply = FaultServer.Reply(headers: ["ETag": etag], body: body)
      if let from {
        reply.status = 206
        reply.headers["Content-Range"] = "bytes \(from)-\(body.count - 1)/\(body.count)"
        reply.body = Data(body.dropFirst(from))
      }
      reply.sendBytes = sendBytes
      reply.stall = stall
      return reply
    }
  }

  private func install(_ release: Release) throws {
    serve(release)
    XCTAssertEqual(installer(World(otaDir)).install(release.offer).code, .staged)
  }

  @discardableResult
  private func launch() -> BootCoordinator {
    let coordinator = World(otaDir).coordinator
    _ = coordinator.prepareLaunch()
    return coordinator
  }

  private func confirm(_ release: Release) throws {
    try install(release)
    XCTAssertTrue(try launch().notifyAppReady())
  }

  /// Stages `release`, launches it and lets it fail until a rollback is due.
  private func condemn(_ release: Release) throws {
    try install(release)
    let world = World(otaDir)
    _ = world.coordinator.prepareLaunch()
    for _ in 0..<2 { _ = try world.watchdog.beginBoot(slotId: release.offer.id) }
  }

  private func copyOfOtaDirectory() -> URL {
    folders += 1
    let copy = root.appendingPathComponent("snapshot-\(folders)", isDirectory: true)
    do {
      try FileManager.default.copyItem(at: otaDir, to: copy)
    } catch {
      XCTFail("snapshot failed: \(error)")
    }
    return copy
  }

  /// A new process over what was on disk at the kill: launch, clean up, install again.
  private func restart(from snapshot: URL, _ release: Release, _ label: String) throws {
    otaDir = snapshot
    serve(release)
    launch()
    let restarted = installer(World(otaDir))
    restarted.cleanUp()
    XCTAssertEqual(names("staging"), [], label)

    let result = restarted.install(release.offer)

    XCTAssertTrue(result.isSuccess, "\(label): \(result.code) \(result.detail ?? "")")
    try assertSlotHolds(release)
    assertNothingLeftOver()
    launch()
    XCTAssertEqual(state().activeSlot, release.offer.id, label)
  }

  private func assertSlotHolds(_ release: Release) throws {
    let directory = slot(release.offer.id)
    for (path, bytes) in release.files {
      XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(path)), bytes, path)
    }
    XCTAssertEqual(
      try Data(contentsOf: directory.appendingPathComponent("manifest.json")),
      Data(release.offer.manifest.utf8)
    )
    XCTAssertEqual(
      try Data(contentsOf: directory.appendingPathComponent("manifest.json.sig")),
      Data(release.offer.signature.utf8)
    )
  }

  private func assertNothingLeftOver() {
    XCTAssertEqual(names("staging"), [])
    XCTAssertEqual(names("downloads"), [])
  }

  /// Runs `block` on another thread; it must not be waiting for anything the caller holds.
  private func finishes(_ what: String, _ block: @escaping () -> Void) {
    let done = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
      block()
      done.signal()
    }
    XCTAssertTrue(done.wait(timeout: .now() + 5) == .success, "\(what) is blocked")
  }
}

private final class Box<Value>: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: Value

  init(_ value: Value) { stored = value }

  var value: Value {
    get {
      lock.lock()
      defer { lock.unlock() }
      return stored
    }
    set {
      lock.lock()
      defer { lock.unlock() }
      stored = newValue
    }
  }

  func update(_ change: (inout Value) -> Void) {
    lock.lock()
    defer { lock.unlock() }
    change(&stored)
  }
}

/// The real file system with a hook before reads, writes and removals.
private final class HookedFileIo: FileIo, @unchecked Sendable {
  private let delegate = RealFileIo()
  var onRead: ((URL) throws -> Void)?
  var onWrite: ((URL, Data) throws -> Void)?
  var onRemove: ((URL) -> Void)?

  func writeAtomic(target: URL, temporary: URL, bytes: Data) throws {
    try onWrite?(target, bytes)
    try delegate.writeAtomic(target: target, temporary: temporary, bytes: bytes)
  }

  func readData(from file: URL) throws -> Data {
    try onRead?(file)
    return try delegate.readData(from: file)
  }

  func removeItem(_ url: URL) throws {
    onRemove?(url)
    try delegate.removeItem(url)
  }

  func fileExists(_ url: URL) -> Bool { delegate.fileExists(url) }
  func isFile(_ url: URL) -> Bool { delegate.isFile(url) }
  func isDirectory(_ url: URL) -> Bool { delegate.isDirectory(url) }
  func createDirectory(_ url: URL) throws { try delegate.createDirectory(url) }
  func listDirectoryNames(_ url: URL) throws -> [String] { try delegate.listDirectoryNames(url) }
  func moveItem(from: URL, to: URL) throws { try delegate.moveItem(from: from, to: to) }
}
