import Foundation

/// One small file in which JavaScript keeps its usage reports, next to the OTA state and, like it,
/// left out of backups. Native does not look inside. Mirrors `ReportStore.kt`.
///
/// In a build with reports `disabled`, nothing is kept and `read` fails, which is what tells
/// JavaScript to collect and send nothing. An update cannot change that: the setting is in the app.
struct ReportStore {
  static let maxBytes = 256 * 1024

  private let directory: URL
  private let io: FileIo
  private let disabled: Bool

  struct Disabled: Error, CustomStringConvertible {
    let description = "usage reports are switched off in this build"
  }

  init(directory: URL, io: FileIo = RealFileIo(), disabled: Bool = false) {
    self.directory = directory
    self.io = io
    self.disabled = disabled
  }

  private var file: URL { directory.appendingPathComponent("reports.json") }
  private var temporary: URL { directory.appendingPathComponent("reports.json.tmp") }

  /// Nil when nothing is stored, or more than could have been written here. Throws if unreadable.
  func read() throws -> String? {
    if disabled {
      _ = try write(nil)
      throw Disabled()
    }
    guard io.fileExists(file) else { return nil }
    let data = try io.readData(from: file)
    guard data.count <= Self.maxBytes else { return nil }
    return String(data: data, encoding: .utf8)
  }

  /// Nil deletes it. False, and nothing changes, when `text` is too large.
  func write(_ text: String?) throws -> Bool {
    guard let text else {
      if io.fileExists(temporary) { try io.removeItem(temporary) }
      if io.fileExists(file) { try io.removeItem(file) }
      return true
    }
    if disabled {
      _ = try write(nil)
      return false
    }
    let data = Data(text.utf8)
    guard data.count <= Self.maxBytes else { return false }
    try io.writeAtomic(target: file, temporary: temporary, bytes: data)
    var folder = directory
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? folder.setResourceValues(values)
    return true
  }
}
