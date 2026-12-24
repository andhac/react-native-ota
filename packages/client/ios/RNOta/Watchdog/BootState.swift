import Foundation

struct BootState: Equatable, Sendable {
  var schemaVersion: Int
  var bootAttempt: Int
  var lastSuccessfulBoot: Int
  var status: BootStatus
  var consecutiveFailures: Int
  var lastFailureReason: BootFailureReason
  /// Target of a rollback that has been started but not acknowledged by `BootWatchdog.reset`.
  /// Slot id, or "" for the embedded bundle; nil when no rollback is in flight.
  var rollbackTarget: String?
  /// Slot the attempt and failure counters belong to; nil when unknown.
  var bootSlot: String?
  /// Last slot that confirmed a successful boot under this binary.
  var confirmedSlot: String?

  static let empty = BootState(
    schemaVersion: BootPaths.supportedSchemaVersion,
    bootAttempt: 0,
    lastSuccessfulBoot: 0,
    status: .idle,
    consecutiveFailures: 0,
    lastFailureReason: .none
  )

  init(
    schemaVersion: Int = BootPaths.supportedSchemaVersion,
    bootAttempt: Int = 0,
    lastSuccessfulBoot: Int = 0,
    status: BootStatus = .idle,
    consecutiveFailures: Int = 0,
    lastFailureReason: BootFailureReason = .none,
    rollbackTarget: String? = nil,
    bootSlot: String? = nil,
    confirmedSlot: String? = nil
  ) {
    self.schemaVersion = schemaVersion
    self.bootAttempt = bootAttempt
    self.lastSuccessfulBoot = lastSuccessfulBoot
    self.status = status
    self.consecutiveFailures = consecutiveFailures
    self.lastFailureReason = lastFailureReason
    self.rollbackTarget = rollbackTarget
    self.bootSlot = bootSlot
    self.confirmedSlot = confirmedSlot
  }
}
