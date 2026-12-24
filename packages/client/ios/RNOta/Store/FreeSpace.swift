import Foundation

/// Public only because a public initialiser uses it as a default value.
public enum FreeSpace {
  /// Usable bytes on the volume holding a directory, which may not exist yet. Nil when unknown.
  /// Counts space the system would purge to make room, where the volume reports it.
  public static func usableBytes(at directory: URL) -> Int64? {
    var existing = directory.standardizedFileURL
    while !FileManager.default.fileExists(atPath: existing.path), existing.pathComponents.count > 1 {
      existing.deleteLastPathComponent()
    }
    let values = try? existing.resourceValues(forKeys: [
      .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
    ])
    if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
      return important
    }
    return values?.volumeAvailableCapacity.map(Int64.init)
  }
}
