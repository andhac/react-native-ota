import Foundation

/// Canonical relative paths under `<app-data>/ota/`.
enum OtaPaths {
  static let otaDirName = "ota"
  static let stateFileName = "state.json"
  static let stateTempFileName = "state.json.tmp"
  static let bootFileName = "boot.json"
  static let slotsDirName = "slots"
  /// Where the installer builds a slot, and where slots wait to be deleted.
  static let stagingDirName = "staging"
  static let downloadsDirName = "downloads"
  static let bundleFileName = "bundle.hbc"
  static let manifestFileName = "manifest.json"
  static let assetsDirName = "assets"
  static let supportedSchemaVersion = 2

  /// slot-id: `[A-Za-z0-9][A-Za-z0-9._-]{0,63}`
  static let slotIdPattern = #"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"#
}
