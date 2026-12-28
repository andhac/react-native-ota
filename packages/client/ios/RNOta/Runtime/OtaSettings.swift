import CoreFoundation
import Foundation

/// Reads the app's native OTA settings: `RNOta*` Info.plist keys on iOS, `com.rnota.*` manifest
/// meta-data on Android. JavaScript cannot set any of them. See RUNTIME.md; mirrors
/// `OtaSettings.kt`.
///
/// Any wrong value rejects the whole configuration; nothing falls back to a default.
enum OtaSettings {
  static let publicKeys = "RNOtaPublicKeys"
  static let runtimeVersion = "RNOtaRuntimeVersion"
  static let maxPackageSizeMiB = "RNOtaMaxPackageSizeMiB"
  static let maxExtractedSizeMiB = "RNOtaMaxExtractedSizeMiB"
  static let freeSpaceReserveMiB = "RNOtaFreeSpaceReserveMiB"
  static let minimumSequence = "RNOtaMinimumSequence"
  static let allowInsecureHttp = "RNOtaAllowInsecureHttp"
  static let disableReports = "RNOtaDisableReports"

  private static let mib: Int64 = 1024 * 1024
  private static let largestMiB: Int64 = 1024 * 1024
  private static let largestExact: Int64 = (1 << 53) - 1

  struct Invalid: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
  }

  static func parse(_ values: [String: Any], isDebugBuild: Bool) throws -> InstallerConfig {
    var config = InstallerConfig(
      trustedPublicKeys: try keys(values),
      runtimeVersion: try string(values[runtimeVersion], runtimeVersion)
    )
    if let size = try mebibytes(values, maxPackageSizeMiB, smallest: 1) { config.maxPackageSize = size }
    if let size = try mebibytes(values, maxExtractedSizeMiB, smallest: 1) { config.maxExtractedSize = size }
    if let size = try mebibytes(values, freeSpaceReserveMiB, smallest: 0) { config.freeSpaceReserve = size }
    config.minimumSequence = try integer(values, minimumSequence)
    config.allowInsecureHttp = try boolean(values, allowInsecureHttp) ?? false
    // A release build may use plain HTTP only to the device itself.
    config.insecureHttpLoopbackOnly = !isDebugBuild
    if let problem = config.problem() { throw Invalid(problem) }
    return config
  }

  /// A build of the app that never sends usage reports, whatever its JavaScript says.
  static func reportsDisabled(_ values: [String: Any]) throws -> Bool {
    try boolean(values, disableReports) ?? false
  }

  /// An array of keys, or one string with commas between them.
  private static func keys(_ values: [String: Any]) throws -> [Data] {
    let listed: [String]
    if let array = values[publicKeys] as? [String] {
      listed = array
    } else {
      listed = try string(values[publicKeys], publicKeys).split(separator: ",", omittingEmptySubsequences: false)
        .map(String.init)
    }
    return try listed.map { entry in
      let hex = Array(entry.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
      let digits = hex.compactMap { Character(UnicodeScalar($0)).hexDigitValue }
      guard hex.count == 64, digits.count == 64 else {
        throw Invalid("\(publicKeys) must be 64-digit hex keys")
      }
      return Data(stride(from: 0, to: 64, by: 2).map { UInt8(digits[$0] << 4 | digits[$0 + 1]) })
    }
  }

  private static func string(_ value: Any?, _ key: String) throws -> String {
    guard let value else { throw Invalid("\(key) is not set") }
    guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw Invalid("\(key) must be a non-empty string")
    }
    return text
  }

  private static func integer(_ values: [String: Any], _ key: String) throws -> Int64? {
    guard let value = values[key] else { return nil }
    var number: Int64?
    if let text = value as? String {
      let plain = text.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
      if plain, text == "0" || !text.hasPrefix("0") { number = Int64(text) }
    } else if let boxed = value as? NSNumber, !isBoolean(value), !CFNumberIsFloatType(boxed as CFNumber) {
      number = boxed.int64Value
    }
    guard let number, (0...largestExact).contains(number) else { throw Invalid("\(key) must be a whole number") }
    return number
  }

  private static func mebibytes(_ values: [String: Any], _ key: String, smallest: Int64) throws -> Int64? {
    guard let number = try integer(values, key) else { return nil }
    guard (smallest...largestMiB).contains(number) else {
      throw Invalid("\(key) must be from \(smallest) to \(largestMiB)")
    }
    return number * mib
  }

  private static func boolean(_ values: [String: Any], _ key: String) throws -> Bool? {
    guard let value = values[key] else { return nil }
    if isBoolean(value), let flag = value as? Bool { return flag }
    switch value as? String {
    case "true": return true
    case "false": return false
    default: throw Invalid("\(key) must be true or false")
    }
  }

  /// A number 1 also casts to `Bool`, so the type has to be asked.
  private static func isBoolean(_ value: Any) -> Bool {
    CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
  }
}
