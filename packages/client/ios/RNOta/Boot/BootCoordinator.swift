import Foundation

/// Runs one launch: decides the bundle and keeps the Store, Watchdog and Rollback Engine in step.
///
/// The host calls ``prepareLaunch()`` once for every JavaScript instance it starts, before loading
/// the bundle, and sends that instance's `notifyAppReady` to the same coordinator.
public final class BootCoordinator: @unchecked Sendable {
  private let store: BundleStore
  private let watchdog: BootWatchdog
  private let resolver: BundleResolver
  private let rollback: RollbackEngine
  private let lock = NSRecursiveLock()

  /// OTA slot handed to the host by the latest ``prepareLaunch()``; nil for the embedded bundle.
  private var launchedSlot: String?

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
      launchedSlot = slot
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

    launchedSlot = slot
    return resolution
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
