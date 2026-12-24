import Foundation

/// M6 — Boot Watchdog (iOS).
///
/// Owns `boot.json` only. Reports when rollback is advised; never mutates Bundle Store.
public final class BootWatchdog: @unchecked Sendable {
  private let config: BootWatchdogConfig
  private let io: FileIo
  private let lock = NSRecursiveLock()
  private let bootFile: URL
  private let bootTempFile: URL
  private var cached: BootState = .empty

  public init(config: BootWatchdogConfig) {
    self.config = config
    self.io = config.fileIo
    self.bootFile = config.otaDirectory.appendingPathComponent(BootPaths.bootFileName)
    self.bootTempFile = config.otaDirectory.appendingPathComponent(BootPaths.bootTempFileName)
  }

  /// Records the start of a launch.
  ///
  /// `slotId` names the slot being launched. Counters recorded for a different slot are
  /// discarded, so a new update never inherits the failures of the one it replaces.
  @discardableResult
  public func beginBoot(slotId: String? = nil) throws -> BootResult {
    try withLock {
      var previous = try readStateLocked()
      if let slotId, let recorded = previous.bootSlot, recorded != slotId {
        previous.status = .idle
        previous.consecutiveFailures = 0
        previous.lastFailureReason = .none
        previous.rollbackTarget = nil
      }
      var next = previous
      next.schemaVersion = config.supportedSchemaVersion
      next.bootAttempt = previous.bootAttempt + 1
      next.bootSlot = OtaStateCodec.sanitizeSlotId(slotId) ?? previous.bootSlot
      switch previous.status {
      case .pending:
        let failures = previous.consecutiveFailures + 1
        let rollback = failures >= config.maxFailedAttempts
        next.status = rollback ? .rollbackRequired : .pending
        next.consecutiveFailures = failures
        next.lastFailureReason = rollback ? .repeatedFailures : .incompleteBoot
      case .rollbackRequired:
        next.lastFailureReason = .repeatedFailures
      case .idle, .confirmed:
        next.status = .pending
        next.lastFailureReason = .none
      }
      // A slot that is being rolled back is no longer proven.
      if next.status == .rollbackRequired, next.bootSlot == previous.confirmedSlot {
        next.confirmedSlot = nil
      }
      try writeStateLocked(next)
      cached = next
      return toResult(next)
    }
  }

  @discardableResult
  public func markBootSuccessful() throws -> BootResult {
    try withLock {
      let previous = try readStateLocked()
      let next = BootState(
        schemaVersion: config.supportedSchemaVersion,
        bootAttempt: previous.bootAttempt,
        lastSuccessfulBoot: previous.bootAttempt,
        status: .confirmed,
        consecutiveFailures: 0,
        lastFailureReason: .none,
        bootSlot: previous.bootSlot,
        confirmedSlot: previous.bootSlot ?? previous.confirmedSlot
      )
      try writeStateLocked(next)
      cached = next
      return toResult(next)
    }
  }

  public func currentStatus() throws -> BootStatus {
    try withLock { try readStateLocked().status }
  }

  public func requiresRollback() throws -> Bool {
    try withLock { try readStateLocked().status == .rollbackRequired }
  }

  /// Durably records where a rollback is about to move the pointers (`targetSlotId` nil means
  /// embedded). If the process dies or `reset` fails after the pointers moved, the Rollback
  /// Engine uses this to finish the same transition instead of choosing a new target.
  /// Cleared by `reset` and `markBootSuccessful`.
  public func beginRollback(targetSlotId: String?) throws {
    try withLock {
      var next = try readStateLocked()
      next.schemaVersion = config.supportedSchemaVersion
      next.rollbackTarget = targetSlotId ?? ""
      try writeStateLocked(next)
      cached = next
    }
  }

  /// Clears counters and any recorded rollback. The confirmed slot is kept unless
  /// `forgetConfirmed` is set. Does not touch `state.json` or slots.
  @discardableResult
  public func reset(forgetConfirmed: Bool = false) throws -> BootResult {
    try withLock {
      // Read even when nothing is kept: an unreadable file must not be replaced.
      let stored = try readStateLocked()
      let confirmed = forgetConfirmed ? nil : stored.confirmedSlot
      let normalized = BootState(
        schemaVersion: config.supportedSchemaVersion,
        bootAttempt: 0,
        lastSuccessfulBoot: 0,
        status: .idle,
        consecutiveFailures: 0,
        lastFailureReason: .none,
        confirmedSlot: confirmed
      )
      try writeStateLocked(normalized)
      cached = normalized
      return toResult(normalized)
    }
  }

  /// Read-only snapshot. Like every call here, throws ``BootStateUnreadableError`` if the file
  /// cannot be read.
  public func currentState() throws -> BootState {
    try withLock { try readStateLocked() }
  }

  private func readStateLocked() throws -> BootState {
    if io.fileExists(bootTempFile) {
      try? io.removeItem(bootTempFile)
    }
    guard io.isFile(bootFile) else { return .empty }
    // A file that cannot be read is not a corrupt one: writing over it would lose the counters.
    let bytes: Data
    do {
      bytes = try io.readData(from: bootFile)
    } catch {
      throw BootStateUnreadableError()
    }
    if let decoded = BootStateCodec.decode(bytes: bytes, supportedSchemaVersion: config.supportedSchemaVersion) {
      return decoded
    }
    return BootState(
      schemaVersion: config.supportedSchemaVersion,
      lastFailureReason: .corruptBootState
    )
  }

  private func writeStateLocked(_ state: BootState) throws {
    try io.createDirectory(config.otaDirectory)
    try io.writeAtomic(target: bootFile, temporary: bootTempFile, bytes: BootStateCodec.encode(state))
  }

  private func toResult(_ state: BootState) -> BootResult {
    BootResult(
      bootAttempt: state.bootAttempt,
      status: state.status,
      requiresRollback: state.status == .rollbackRequired,
      failureReason: state.lastFailureReason,
      consecutiveFailures: state.consecutiveFailures
    )
  }

  private func withLock<T>(_ body: () throws -> T) rethrows -> T {
    lock.lock()
    defer { lock.unlock() }
    return try body()
  }
}
