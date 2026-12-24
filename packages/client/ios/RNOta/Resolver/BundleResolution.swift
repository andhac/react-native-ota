import Foundation

/// Result of one synchronous resolution pass (M1).
struct BundleResolution: Equatable, Sendable {
  var source: BundleSource
  /// Absolute filesystem path when ``source`` is ``BundleSource/ota``; otherwise `nil`.
  var bundlePath: String?
  var slotId: String?
  var reason: ResolutionReason

  static func embedded(reason: ResolutionReason) -> BundleResolution {
    BundleResolution(source: .embedded, bundlePath: nil, slotId: nil, reason: reason)
  }

  static func ota(absolutePath: String, slotId: String) -> BundleResolution {
    BundleResolution(
      source: .ota,
      bundlePath: absolutePath,
      slotId: slotId,
      reason: .activeBundle
    )
  }
}
