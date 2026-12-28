import Foundation
import XCTest

@testable import RNOtaStore

/// Mirrors `OtaRuntimeTest.kt`.
final class OtaRuntimeTests: XCTestCase {
  private var root: URL!
  private var otaDir: URL!
  private var log: [String] = []

  override func setUpWithError() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("ota-runtime-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    otaDir = root.appendingPathComponent("ota", isDirectory: true)
    log = []
  }

  override func tearDownWithError() throws {
    try? FileManager.default.removeItem(at: root)
  }

  // MARK: - Settings

  func testSettingsTakeDefaultsForWhatIsNotSet() throws {
    let config = try OtaSettings.parse(settings(), isDebugBuild: false)

    XCTAssertEqual(config.trustedPublicKeys, [Data(repeating: 0xab, count: 32)])
    XCTAssertEqual(config.runtimeVersion, "1.0.0")
    let defaults = InstallerConfig(trustedPublicKeys: config.trustedPublicKeys, runtimeVersion: "1.0.0")
    XCTAssertEqual(config.maxPackageSize, defaults.maxPackageSize)
    XCTAssertEqual(config.maxExtractedSize, defaults.maxExtractedSize)
    XCTAssertEqual(config.freeSpaceReserve, defaults.freeSpaceReserve)
    XCTAssertNil(config.minimumSequence)
    XCTAssertFalse(config.allowInsecureHttp)
    XCTAssertTrue(config.insecureHttpLoopbackOnly)
  }

  func testSettingsReadEveryValue() throws {
    let first = String(repeating: "AB", count: 32)
    let second = String(repeating: "01", count: 32)

    for keys in ["\(first) , \(second)", [first, second]] as [Any] {
      let config = try OtaSettings.parse(
        settings([
          OtaSettings.publicKeys: keys,
          // Info.plist numbers arrive boxed.
          OtaSettings.maxPackageSizeMiB: NSNumber(value: 10),
          OtaSettings.maxExtractedSizeMiB: "20",
          OtaSettings.freeSpaceReserveMiB: 0,
          OtaSettings.minimumSequence: "9007199254740991",
          OtaSettings.allowInsecureHttp: NSNumber(value: true),
        ]),
        isDebugBuild: true
      )

      XCTAssertEqual(config.trustedPublicKeys.count, 2)
      XCTAssertEqual(config.trustedPublicKeys.last, Data(repeating: 1, count: 32))
      XCTAssertEqual(config.maxPackageSize, 10 * 1024 * 1024)
      XCTAssertEqual(config.maxExtractedSize, 20 * 1024 * 1024)
      XCTAssertEqual(config.freeSpaceReserve, 0)
      XCTAssertEqual(config.minimumSequence, 9_007_199_254_740_991)
      XCTAssertTrue(config.allowInsecureHttp)
      XCTAssertFalse(config.insecureHttpLoopbackOnly)
    }
  }

  func testSettingsAnyWrongValueRejectsThemAll() {
    let key = String(repeating: "ab", count: 32)
    let wrong: [(String, Any?)] = [
      (OtaSettings.publicKeys, nil),
      (OtaSettings.publicKeys, ""),
      (OtaSettings.publicKeys, [String]()),
      (OtaSettings.publicKeys, String(repeating: "ab", count: 31)),
      (OtaSettings.publicKeys, String(repeating: "zz", count: 32)),
      (OtaSettings.publicKeys, "\(key),"),
      (OtaSettings.runtimeVersion, nil),
      (OtaSettings.runtimeVersion, " "),
      (OtaSettings.runtimeVersion, NSNumber(value: 1.0)),
      (OtaSettings.maxPackageSizeMiB, 0),
      (OtaSettings.maxPackageSizeMiB, -1),
      (OtaSettings.maxPackageSizeMiB, NSNumber(value: 1.5)),
      (OtaSettings.maxPackageSizeMiB, "1e3"),
      (OtaSettings.maxExtractedSizeMiB, 2_000_000),
      (OtaSettings.freeSpaceReserveMiB, NSNumber(value: true)),
      (OtaSettings.minimumSequence, 0),
      (OtaSettings.minimumSequence, "9007199254740992"),
      (OtaSettings.allowInsecureHttp, "yes"),
      (OtaSettings.allowInsecureHttp, NSNumber(value: 1)),
    ]

    for (name, value) in wrong {
      var values = settings()
      values[name] = value
      XCTAssertThrowsError(try OtaSettings.parse(values, isDebugBuild: false), "\(name) = \(String(describing: value))")
      XCTAssertNil(runtime(values: values), "\(name) = \(String(describing: value))")
    }
  }

  // MARK: - Launch

  func testReportsAreDisabledOnlyWhenTheBuildSaysSo() throws {
    let key = OtaSettings.disableReports
    XCTAssertFalse(try OtaSettings.reportsDisabled(settings()))
    XCTAssertFalse(try OtaSettings.reportsDisabled(settings([key: "false"])))
    XCTAssertTrue(try OtaSettings.reportsDisabled(settings([key: NSNumber(value: true)])))
    XCTAssertTrue(try OtaSettings.reportsDisabled(settings([key: "true"])))
    XCTAssertThrowsError(try OtaSettings.reportsDisabled(settings([key: "yes"])))
  }

  func testDisabledReportsDeleteAnEarlierBuildsAndUpdatesStillWork() throws {
    try stage("rel-a", 1)
    let kept = otaDir.appendingPathComponent("reports.json")
    try Data("{}".utf8).write(to: kept)

    let runtime = try XCTUnwrap(runtime(values: settings([OtaSettings.disableReports: "true"])))

    XCTAssertFalse(FileManager.default.fileExists(atPath: kept.path))
    XCTAssertThrowsError(try runtime.reports.read())
    XCTAssertEqual(runtime.launchBundleURL()?.lastPathComponent, "bundle.hbc")
  }

  func testAWrongReportsSettingLeavesOtaOff() {
    XCTAssertNil(runtime(values: settings([OtaSettings.disableReports: "no"])))
  }

  func testLaunchWithNothingDownloadedUsesTheAppBundle() throws {
    XCTAssertNil(try XCTUnwrap(runtime()).launchBundleURL())
    XCTAssertEqual(log, [])
  }

  func testLaunchReturnsAStagedReleaseAndCountsTheAttempt() throws {
    try stage("rel-a", 1)
    let first = try XCTUnwrap(runtime())

    let url = first.launchBundleURL()

    XCTAssertEqual(url?.path, otaDir.appendingPathComponent("slots/rel-a/bundle.hbc").path)
    XCTAssertEqual(first.coordinator.launchedSlotId, "rel-a")
    XCTAssertTrue(try first.coordinator.notifyAppReady())
    XCTAssertEqual(try XCTUnwrap(runtime()).launchBundleURL(), url)
  }

  func testLaunchGivesUpOnAReleaseThatNeverBecomesReady() throws {
    try stage("rel-a", 1)

    XCTAssertNotNil(try XCTUnwrap(runtime()).launchBundleURL())
    XCTAssertNotNil(try XCTUnwrap(runtime()).launchBundleURL())
    XCTAssertNil(try XCTUnwrap(runtime()).launchBundleURL())
  }

  func testLaunchAfterANewStoreBinaryUsesTheAppBundle() throws {
    try stage("rel-a", 1)
    XCTAssertNotNil(try XCTUnwrap(runtime()).launchBundleURL())

    let updated = try XCTUnwrap(runtime(binaryVersion: "1.0+2"))

    XCTAssertNil(updated.launchBundleURL())
    XCTAssertNil(updated.coordinator.launchedSlotId)
  }

  func testLaunchAfterTheRuntimeVersionAloneChangesUsesTheAppBundle() throws {
    try stage("rel-a", 1)
    XCTAssertNotNil(try XCTUnwrap(runtime()).launchBundleURL())

    let rebuilt = try XCTUnwrap(runtime(values: settings([OtaSettings.runtimeVersion: "2.0.0"])))

    XCTAssertNil(rebuilt.launchBundleURL())
  }

  func testStoredVersionKeepsItsTwoPartsApart() {
    XCTAssertEqual(OtaRuntime.storedVersion("1.0+1", "1.0.0"), "5:1.0+1/1.0.0")
    // Bytes, so that both platforms write the same text.
    XCTAssertEqual(OtaRuntime.storedVersion("é1", "2"), "3:é1/2")
    let alike = [("a/b", "c"), ("a", "b/c"), ("1:a", "b"), ("1", ":a/b"), ("12", "3"), ("1", "23")]
    XCTAssertEqual(Set(alike.map { OtaRuntime.storedVersion($0.0, $0.1) }).count, alike.count)
  }

  func testLaunchInADebugBuildTouchesNothing() throws {
    try stage("rel-a", 1)
    let state = try Data(contentsOf: otaDir.appendingPathComponent("state.json"))
    let boot = try Data(contentsOf: otaDir.appendingPathComponent("boot.json"))

    let debug = try XCTUnwrap(runtime(isDebugBuild: true))

    XCTAssertNil(debug.launchBundleURL())
    XCTAssertFalse(try debug.coordinator.notifyAppReady())
    XCTAssertEqual(try Data(contentsOf: otaDir.appendingPathComponent("state.json")), state)
    XCTAssertEqual(try Data(contentsOf: otaDir.appendingPathComponent("boot.json")), boot)
  }

  func testCreateNeverThrows() {
    XCTAssertNil(OtaRuntime.create(environment: { throw CocoaError(.fileNoSuchFile) }, log: { log.append($0) }))
    XCTAssertNil(runtime(binaryVersion: " "))
    XCTAssertEqual(log.count, 2)
  }

  func testLaunchWithAnUnusableDirectoryUsesTheAppBundle() throws {
    try Data("a file where the directory should be".utf8).write(to: otaDir)

    XCTAssertNil(try XCTUnwrap(runtime()).launchBundleURL())
    XCTAssertFalse(log.isEmpty)
  }

  // MARK: - Helpers

  func testABackgroundStartOpensNoAttemptUntilTheAppIsSeen() throws {
    try stage("rel-a", 1)
    let runtime = try XCTUnwrap(runtime(isBackground: { true }))
    let watchdog = BootWatchdog(config: BootWatchdogConfig(otaDirectory: otaDir))

    XCTAssertNotNil(runtime.launchBundleURL())
    XCTAssertEqual(try watchdog.currentState().bootAttempt, 0)
    runtime.becameVisible()

    XCTAssertEqual(try watchdog.currentState().bootAttempt, 1)
  }

  func testStartsNotInTheBackgroundDropAReleaseThatNeverBecomesReady() throws {
    try stage("rel-a", 1)

    // Each start is a process of its own that ends with nothing shown or confirmed.
    XCTAssertNotNil(try XCTUnwrap(runtime()).launchBundleURL())
    XCTAssertNotNil(try XCTUnwrap(runtime()).launchBundleURL())

    XCTAssertNil(try XCTUnwrap(runtime()).launchBundleURL())
  }

  private func settings(_ changes: [String: Any] = [:]) -> [String: Any] {
    let base: [String: Any] = [
      OtaSettings.publicKeys: String(repeating: "ab", count: 32),
      OtaSettings.runtimeVersion: "1.0.0",
    ]
    return base.merging(changes) { _, new in new }
  }

  private func runtime(
    binaryVersion: String = "1.0+1",
    isDebugBuild: Bool = false,
    values: [String: Any]? = nil,
    isBackground: @escaping () -> Bool = { false }
  ) -> OtaRuntime? {
    let environment = OtaEnvironment(
      otaDirectory: otaDir,
      binaryVersion: binaryVersion,
      isDebugBuild: isDebugBuild,
      settings: values ?? settings(),
      isBackground: isBackground
    )
    return OtaRuntime.create(environment: { environment }, log: { log.append($0) })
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
