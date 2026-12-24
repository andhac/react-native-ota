import Foundation

/// Configuration for ``BundleStore``.
struct BundleStoreConfig: Sendable {
  var otaDirectory: URL
  var installedBinaryVersion: String?
  var supportedSchemaVersion: Int
  var fileIo: FileIo

  init(
    otaDirectory: URL,
    installedBinaryVersion: String? = nil,
    supportedSchemaVersion: Int = OtaPaths.supportedSchemaVersion,
    fileIo: FileIo = RealFileIo()
  ) {
    self.otaDirectory = otaDirectory
    self.installedBinaryVersion = installedBinaryVersion
    self.supportedSchemaVersion = supportedSchemaVersion
    self.fileIo = fileIo
  }
}
