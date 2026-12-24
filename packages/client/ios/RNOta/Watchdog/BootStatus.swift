import Foundation

enum BootStatus: String, Sendable, Equatable {
  case idle
  case pending
  case confirmed
  case rollbackRequired = "rollback_required"
}
