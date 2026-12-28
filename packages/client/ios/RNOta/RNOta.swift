import Foundation
#if canImport(UIKit)
import UIKit
#endif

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
  static let runtime: OtaRuntime? = {
    let runtime = OtaRuntime.create(environment: environment) { message in
      NSLog("RNOta: %@", message)
    }
    #if canImport(UIKit)
    // Registered before the first launch, so that a background start cannot become active unseen.
    if let runtime {
      NotificationCenter.default.addObserver(
        forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil
      ) { _ in runtime.becameVisible() }
    }
    #endif
    return runtime
  }()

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
      settings: info.filter { $0.key.hasPrefix("RNOta") },
      isBackground: isBackground
    )
  }

  /// See `BackgroundStart`. React Native asks for the bundle on the main thread; a question from
  /// any other thread is not answered, and the start is counted.
  private static func isBackground() -> Bool {
    #if canImport(UIKit)
    guard Thread.isMainThread else { return false }
    let state = MainActor.assumeIsolated { UIApplication.shared.applicationState }
    let role = BackgroundStart.processRole()
    let background = BackgroundStart.isCertain(stateIsBackground: state == .background, role: role)
    // For device checks: a start wrongly left uncounted shows nowhere else.
    if background {
      NSLog(
        "RNOta: background start (state %ld, role %d): counted once the app is seen",
        state.rawValue, Int32(role?.rawValue ?? -99)
      )
    }
    return background
    #else
    return false
    #endif
  }
}
