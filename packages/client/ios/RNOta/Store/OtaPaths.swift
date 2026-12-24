import Foundation

/// Canonical relative paths under `<app-data>/ota/`.
public enum OtaPaths {
  public static let otaDirName = "ota"
  public static let stateFileName = "state.json"
  public static let stateTempFileName = "state.json.tmp"
  public static let bootFileName = "boot.json"
  public static let slotsDirName = "slots"
  /// Where the installer builds a slot, and where slots wait to be deleted.
  public static let stagingDirName = "staging"
  public static let downloadsDirName = "downloads"
  public static let bundleFileName = "bundle.hbc"
  public static let manifestFileName = "manifest.json"
  public static let assetsDirName = "assets"
  public static let supportedSchemaVersion = 2

  /// slot-id: `[A-Za-z0-9][A-Za-z0-9._-]{0,63}`
  public static let slotIdPattern = #"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"#
}
