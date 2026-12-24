import Foundation

struct BootResult: Equatable, Sendable {
  var bootAttempt: Int
  var status: BootStatus
  var requiresRollback: Bool
  var failureReason: BootFailureReason
  var consecutiveFailures: Int
}
