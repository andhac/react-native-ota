import Foundation

struct BootWatchdogConfig: Sendable {
  var otaDirectory: URL
  var maxFailedAttempts: Int
  var supportedSchemaVersion: Int
  var fileIo: FileIo

  init(
    otaDirectory: URL,
    maxFailedAttempts: Int = 2,
    supportedSchemaVersion: Int = BootPaths.supportedSchemaVersion,
    fileIo: FileIo = RealFileIo()
  ) {
    precondition(maxFailedAttempts >= 1)
    self.otaDirectory = otaDirectory
    self.maxFailedAttempts = maxFailedAttempts
    self.supportedSchemaVersion = supportedSchemaVersion
    self.fileIo = fileIo
  }
}

enum BootPaths {
  static let bootFileName = "boot.json"
  static let bootTempFileName = "boot.json.tmp"
  static let supportedSchemaVersion = 1
}
