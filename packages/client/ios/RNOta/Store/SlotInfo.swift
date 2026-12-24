import Foundation

/// Snapshot of one slot directory under `ota/slots/<id>/`.
struct SlotInfo: Equatable, Sendable {
  var id: String
  var directory: URL
  var bundleFile: URL
  var manifestFile: URL
  var assetsDirectory: URL
  var isCommitted: Bool
}
