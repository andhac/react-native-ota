import Foundation

/// One small file in which JavaScript keeps its usage reports, next to the OTA state and, like it,
/// left out of backups. Native does not look inside. Mirrors `ReportStore.kt`.
struct ReportStore {
  static let maxBytes = 256 * 1024

  private let directory: URL
  private let io: FileIo

  init(directory: URL, io: FileIo = RealFileIo()) {
    self.directory = directory
    self.io = io
  }

  private var file: URL { directory.appendingPathComponent("reports.json") }
  private var temporary: URL { directory.appendingPathComponent("reports.json.tmp") }

  /// Nil when nothing is stored, or more than could have been written here. Throws if unreadable.
  func read() throws -> String? {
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
