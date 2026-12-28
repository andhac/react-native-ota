import Foundation

/// What the platform knows about the app; gathered by the framework glue.
struct OtaEnvironment {
  var otaDirectory: URL
  /// Version and build number: any new store binary must change it.
  var binaryVersion: String
  var isDebugBuild: Bool
  var settings: [String: Any]
  /// True only when this start is certainly in the background. Asked for each JavaScript instance;
  /// a platform that cannot tell answers false, and the start is counted.
  var isBackground: () -> Bool = { false }
}

/// The OTA objects of one process. The host's launch code and the native module share it;
/// a second coordinator over the same directory would not share its lock. Mirrors `OtaRuntime.kt`.
final class OtaRuntime: @unchecked Sendable {
  let config: InstallerConfig
  let coordinator: BootCoordinator
  /// As the platform reports it, without the runtime version the store remembers with it.
  let binaryVersion: String
  let reports: ReportStore
  private let isDebugBuild: Bool
  private let isBackground: () -> Bool
  private let lock = NSLock()
  private var created: OtaInstaller?

  private init(
    config: InstallerConfig,
    coordinator: BootCoordinator,
    binaryVersion: String,
    reports: ReportStore,
    isDebugBuild: Bool,
    isBackground: @escaping () -> Bool
  ) {
    self.reports = reports
    self.isBackground = isBackground
    self.config = config
    self.coordinator = coordinator
    self.binaryVersion = binaryVersion
    self.isDebugBuild = isDebugBuild
  }

  /// Created on first use, which also cleans up after interrupted installs.
  var installer: OtaInstaller {
    lock.lock()
    defer { lock.unlock() }
    if let created { return created }
    let installer = OtaInstaller(coordinator: coordinator, config: config)
    created = installer
    return installer
  }

  /// What the store remembers of the binary. A slot is bound to its runtime version, so either part
  /// changing drops the slots. Both are free text; the length keeps them apart.
  static func storedVersion(_ binaryVersion: String, _ runtimeVersion: String) -> String {
    "\(binaryVersion.utf8.count):\(binaryVersion)/\(runtimeVersion)"
  }

  /// Nil when OTA cannot run safely; the app then uses its own bundle.
  static func create(environment: () throws -> OtaEnvironment, log: (String) -> Void) -> OtaRuntime? {
    do {
      let app = try environment()
      if app.binaryVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        throw OtaSettings.Invalid("the binary version is unknown")
      }
      let config = try OtaSettings.parse(app.settings, isDebugBuild: app.isDebugBuild)
      let reportsDisabled = try OtaSettings.reportsDisabled(app.settings)
      let reports = ReportStore(directory: app.otaDirectory, disabled: reportsDisabled)
      let store = BundleStore(
        config: BundleStoreConfig(
          otaDirectory: app.otaDirectory,
          installedBinaryVersion: storedVersion(app.binaryVersion, config.runtimeVersion)
        )
      )
      // Prepares the directory. A failure here is met again, and handled, by whoever needs it.
      do { try store.initialize() } catch { log("OTA store failed: \(error)") }
      // What an earlier build kept goes now, not only if JavaScript asks about reports.
      if reportsDisabled {
        do { _ = try reports.write(nil) } catch { log("OTA reports failed: \(error)") }
      }
      let watchdog = BootWatchdog(config: BootWatchdogConfig(otaDirectory: app.otaDirectory))
      return OtaRuntime(
        config: config,
        coordinator: BootCoordinator(store: store, watchdog: watchdog),
        binaryVersion: app.binaryVersion,
        reports: reports,
        isDebugBuild: app.isDebugBuild,
        isBackground: app.isBackground
      )
    } catch {
      log("OTA set-up failed: \(error)")
      return nil
    }
  }

  /// The downloaded bundle to load, or nil for the one in the app. Records a boot attempt, so call
  /// it once for each JavaScript instance that will load the answer.
  func launchBundleURL() -> URL? {
    // Debug builds load from Metro, and a notifyAppReady from there must not confirm a slot.
    if isDebugBuild { return nil }
    let resolution = coordinator.prepareLaunch(isBackground: isBackground)
    guard resolution.source == .ota, let path = resolution.bundlePath else { return nil }
    return URL(fileURLWithPath: path, isDirectory: false)
  }

  /// The app came on screen: see ``BootCoordinator/becameVisible()``.
  func becameVisible() {
    if isDebugBuild { return }
    coordinator.becameVisible()
  }
}
