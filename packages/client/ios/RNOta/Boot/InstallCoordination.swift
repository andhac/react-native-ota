import Foundation

/// One install at a time. `files` also serialises start-up cleanup with an install.
final class InstallGate: @unchecked Sendable {
  private let lock = NSLock()
  private var installing = false
  let files = NSLock()

  /// False when an install is already running.
  func claim() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if installing { return false }
    installing = true
    return true
  }

  func release() {
    lock.lock()
    defer { lock.unlock() }
    installing = false
  }
}

struct InstallSnapshot {
  let state: BundleState
  let launchedSlots: Set<String>
  let rollbackDue: Bool
}

enum CommitRefusal {
  case cancelled
  case rollbackPending
}
