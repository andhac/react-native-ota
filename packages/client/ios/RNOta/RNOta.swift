import Foundation

/// The host app's entry point:
///
/// ```swift
/// override func bundleURL() -> URL? {
///   #if DEBUG
///   RCTBundleURLProvider.sharedSettings().jsBundleURL(forBundleRoot: "index")
///   #else
///   RNOta.bundleURL() ?? Bundle.main.url(forResource: "main", withExtension: "jsbundle")
///   #endif
/// }
/// ```
///
/// Only gathers what `OtaRuntime` needs from the platform.
@objc(RNOta)
public final class RNOta: NSObject {
  static let runtime = OtaRuntime.create(environment: environment) { message in
    NSLog("RNOta: %@", message)
  }

  @objc public static func moduleName() -> String {
    "RNOta"
  }

  /// The downloaded bundle to load, or nil for the one in the app. React Native asks once when it
  /// starts and once for each reload, and each call records a boot attempt.
  @objc public static func bundleURL() -> URL? {
    runtime?.launchBundleURL()
  }

  private static func environment() throws -> OtaEnvironment {
    let info = Bundle.main.infoDictionary ?? [:]
    guard let version = info["CFBundleShortVersionString"] as? String,
          let build = info["CFBundleVersion"] as? String
    else { throw OtaSettings.Invalid("the app has no version or build number") }
    let support = try FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
    )
    #if DEBUG
    let isDebugBuild = true
    #else
    let isDebugBuild = false
    #endif
    return OtaEnvironment(
      // The installer keeps it out of backups.
      otaDirectory: support.appendingPathComponent("ota", isDirectory: true),
      binaryVersion: "\(version)+\(build)",
      isDebugBuild: isDebugBuild,
      settings: info.filter { $0.key.hasPrefix("RNOta") }
    )
  }
}
