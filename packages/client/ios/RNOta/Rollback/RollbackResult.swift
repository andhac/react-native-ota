import Foundation

struct RollbackResult: Equatable, Sendable {
  var performed: Bool
  var decision: RollbackDecision
  var reason: RollbackReason
  var fromSlotId: String?
  var toSlotId: String?
  var activeSlotAfter: String?
  var pendingCleared: Bool
}
