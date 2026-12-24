import Foundation

/// In-memory representation of `state.json` (schema v2).
public struct BundleState: Equatable, Sendable {
  public var schemaVersion: Int
  public var installedBinaryVersion: String?
  public var activeSlot: String?
  public var pendingSlot: String?
  public var previousSlot: String?
  /// Highest sequence ever staged under this binary; nothing at or below it is staged again.
  public var highestStagedSequence: Int64?
  /// Manifest payload SHA-256 of releases the watchdog rolled back; oldest first.
  public var rejectedReleases: [String]
  /// Slot id to manifest payload SHA-256, recorded when the slot was staged.
  public var slotReleases: [String: String]

  public static let empty = BundleState(
    schemaVersion: OtaPaths.supportedSchemaVersion,
    installedBinaryVersion: nil,
    activeSlot: nil,
    pendingSlot: nil,
    previousSlot: nil
  )

  public init(
    schemaVersion: Int = OtaPaths.supportedSchemaVersion,
    installedBinaryVersion: String? = nil,
    activeSlot: String? = nil,
    pendingSlot: String? = nil,
    previousSlot: String? = nil,
    highestStagedSequence: Int64? = nil,
    rejectedReleases: [String] = [],
    slotReleases: [String: String] = [:]
  ) {
    self.schemaVersion = schemaVersion
    self.installedBinaryVersion = installedBinaryVersion
    self.activeSlot = activeSlot
    self.pendingSlot = pendingSlot
    self.previousSlot = previousSlot
    self.highestStagedSequence = highestStagedSequence
    self.rejectedReleases = rejectedReleases
    self.slotReleases = slotReleases
  }

  public func referencedSlotIds() -> Set<String> {
    var ids = Set<String>()
    if let activeSlot { ids.insert(activeSlot) }
    if let pendingSlot { ids.insert(pendingSlot) }
    if let previousSlot { ids.insert(previousSlot) }
    return ids
  }
}
