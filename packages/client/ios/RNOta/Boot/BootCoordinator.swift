import Foundation

/// Runs one launch: decides the bundle and keeps the Store, Watchdog and Rollback Engine in step.
///
/// The host calls ``prepareLaunch()`` once for every JavaScript instance it starts, before loading
/// the bundle, and sends that instance's `notifyAppReady` to the same coordinator.
///
/// Every change to the slot pointers happens under this object's lock: launches, retreats and the
/// installer's staging step, so that none of them can overwrite another. Keep one per process.
/// Lock order: install lock, this lock, then the store's and the watchdog's; never the reverse.
public final class BootCoordinator: @unchecked Sendable {
  let store: BundleStore
  private let watchdog: BootWatchdog
  private let resolver: BundleResolver
  private let rollback: RollbackEngine
  private let lock = NSRecursiveLock()

  /// OTA slot handed to the host by the latest ``prepareLaunch()``; nil for the embedded bundle.
  private var launchedSlot: String?

  /// The OTA slot this process is running, or nil for the embedded bundle.
  var launchedSlotId: String? { withLock { launchedSlot } }

  /// Every slot handed to the host in this process. An earlier instance may still be reading one.
  private var launchedSlots = Set<String>()

  /// Cancels the install that is running, if any.
  private var installCancellation: DownloadCancellation?

  /// Shared by every installer over this coordinator.
  let installGate = InstallGate()

  /// Test seam: runs between reading the state for a promotion and saving it.
  var beforePromotionSave: (() -> Void)?

  public init(store: BundleStore, watchdog: BootWatchdog) {
    self.store = store
    self.watchdog = watchdog
    self.resolver = BundleResolver(store: store)
    self.rollback = RollbackEngine(store: store, watchdog: watchdog)
  }

  /// Returns the bundle to load. Never throws: if a step that protects the app cannot be
  /// completed, the result is the embedded bundle.
  public func prepareLaunch() -> BundleResolution {
    withLock {
      launchedSlot = nil
      // Recovery drops dangling references. Every later step re-reads the disk, so a failed
      // recovery write is not fatal.
      _ = try? store.loadState()
      do {
        // Nothing is changed or launched while the boot history cannot be read.
        _ = try watchdog.currentState()
        try invalidateAfterBinaryUpdate()
        try rollback.rollbackIfNeeded()
        // A failed promotion leaves the current slot active and the update still staged.
        do {
          try promotePending()
        } catch let error as BootStateUnreadableError {
          // Never ignored: the boot history decides what may run.
          throw error
        } catch {}
        return try launch()
      } catch {
        return embedded()
      }
    }
  }

  /// Confirms that the bundle from the latest ``prepareLaunch()`` started successfully.
  ///
  /// Returns false, and writes nothing, for an embedded launch or when the slot is no longer
  /// the one being watched. Throws if the confirmation cannot be persisted.
  @discardableResult
  public func notifyAppReady() throws -> Bool {
    try withLock {
      guard let slot = launchedSlot, try watchdog.currentState().bootSlot == slot else {
        return false
      }
      try watchdog.markBootSuccessful()
      return true
    }
  }

  /// Returns to the embedded bundle and cancels a running install, so that it cannot stage a
  /// release afterwards. Does not wait for the install. Throws if the change cannot be saved.
  @discardableResult
  public func rollbackToEmbedded() throws -> RollbackResult {
    try withLock {
      installCancellation?.cancel()
      return try rollback.rollbackToEmbedded()
    }
  }

  /// As ``rollbackToEmbedded()``, but to the previous slot when there is a usable one.
  @discardableResult
  public func rollbackToPrevious() throws -> RollbackResult {
    try withLock {
      installCancellation?.cancel()
      return try rollback.rollbackToPrevious()
    }
  }

  func registerInstall(_ cancellation: DownloadCancellation) {
    withLock { installCancellation = cancellation }
  }

  func unregisterInstall(_ cancellation: DownloadCancellation) {
    withLock {
      if installCancellation === cancellation { installCancellation = nil }
    }
  }

  /// What an installer decides from. Throws if the state or boot history cannot be read.
  func installSnapshot() throws -> InstallSnapshot {
    try withLock {
      InstallSnapshot(
        state: try store.readStateStrict(),
        launchedSlots: launchedSlots,
        rollbackDue: try watchdog.requiresRollback()
      )
    }
  }

  /// See ``BundleStore/detachUnreferencedSlots(keep:into:)``; slots launched in this process are
  /// kept too.
  func detachUnusedSlots(into: URL) throws -> [URL] {
    try withLock { try store.detachUnreferencedSlots(keep: launchedSlots, into: into) }
  }

  /// Runs `commit`, which stages a release, unless the install was cancelled or a rollback is due.
  /// A due rollback clears the pending slot, and that release could then never be staged again.
  func commitInstall(_ cancellation: DownloadCancellation, _ commit: () throws -> Void) throws -> CommitRefusal? {
    try withLock {
      if cancellation.isCancelled { return .cancelled }
      if try watchdog.requiresRollback() { return .rollbackPending }
      try commit()
      return nil
    }
  }

  /// A bundle built for the previous store binary must not run on this one.
  private func invalidateAfterBinaryUpdate() throws {
    // Also the gate for the whole launch: an unreadable state throws before boot.json changes.
    let state = try store.readStateStrict()
    guard let current = store.installedBinaryVersion else { return }
    guard let written = state.installedBinaryVersion, written != current else { return }
    // Watchdog first: if the process dies in between, the version still differs next launch.
    try watchdog.reset(forgetConfirmed: true)
    // A new binary starts clean: no slots, no sequence mark, no rejected releases.
    try store.saveState(BundleState(installedBinaryVersion: current))
  }

  private func promotePending() throws {
    var state = try store.readStateStrict()
    guard let pending = state.pendingSlot else { return }
    if pending == state.activeSlot {
      state.pendingSlot = nil
      try store.saveState(state)
      return
    }
    guard store.hasCommittedBundle(pending) else { return }
    // Only a confirmed slot may become the rollback target. If the active one never
    // confirmed, keep the last known good slot instead.
    let previous: String?
    if let active = state.activeSlot {
      previous = try active == watchdog.currentState().confirmedSlot ? active : state.previousSlot
    } else {
      previous = nil
    }
    state.activeSlot = pending
    state.pendingSlot = nil
    state.previousSlot = previous == pending ? nil : previous
    beforePromotionSave?()
    try store.saveState(state)
  }

  private func launch() throws -> BundleResolution {
    var resolution = resolver.resolve()
    guard var slot = resolution.slotId else { return resolution }

    let attempt: BootResult
    do {
      attempt = try watchdog.beginBoot(slotId: slot)
    } catch let error as BootStateUnreadableError {
      throw error
    } catch {
      // An unrecorded crash loop can never be detected, so only a proven slot may run.
      guard try watchdog.currentState().confirmedSlot == slot else { return embedded() }
      launched(slot)
      return resolution
    }

    if attempt.requiresRollback {
      try rollback.rollbackIfNeeded()
      resolution = resolver.resolve()
      guard let restored = resolution.slotId else { return resolution }
      slot = restored
      if try watchdog.beginBoot(slotId: slot).requiresRollback {
        return embedded()
      }
    }

    launched(slot)
    return resolution
  }

  private func launched(_ slot: String) {
    launchedSlot = slot
    launchedSlots.insert(slot)
  }

  private func embedded() -> BundleResolution {
    .embedded(reason: .embedded)
  }

  private func withLock<T>(_ body: () throws -> T) rethrows -> T {
    lock.lock()
    defer { lock.unlock() }
    return try body()
  }
}
