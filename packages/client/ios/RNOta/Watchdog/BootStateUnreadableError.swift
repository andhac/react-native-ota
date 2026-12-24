import Foundation

/// `boot.json` exists but cannot be read. Nothing is written over it, so the counters, the
/// confirmed slot and a due rollback survive until it can be read again.
struct BootStateUnreadableError: Error, Equatable, LocalizedError {
  init() {}

  var errorDescription: String? { "Cannot read boot.json" }
}
