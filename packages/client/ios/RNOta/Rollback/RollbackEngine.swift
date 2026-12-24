import Foundation

/// Rollback Engine — flips Bundle Store pointers when the Watchdog requires recovery.
/// Never deletes slots or runs GC. Uses only Bundle Store APIs for `state.json`. Every call throws
/// when that file exists but cannot be read: an unreadable state must not be mistaken for one that
/// is already rolled back.
///
/// A release the watchdog condemned is added to the rejected list in the same `state.json` write
/// that moves the pointers. An explicit retreat rejects nothing.
public final class RollbackEngine: @unchecked Sendable {
  private let store: BundleStore
  private let watchdog: BootWatchdog
  private let lock = NSRecursiveLock()

  public init(store: BundleStore, watchdog: BootWatchdog) {
    self.store = store
    self.watchdog = watchdog
  }

  public func currentRollbackDecision() throws -> RollbackDecision {
    try withLock {
      guard try watchdog.requiresRollback() else { return .noAction }
      let state = try store.readStateStrict()
      if try interruptedTransition(state) != nil { return .noAction }
      return decideTarget(state).decision
    }
  }

  public func canRollback() throws -> Bool {
    try withLock {
      let state = try store.readStateStrict()
      return usablePrevious(state) != nil || state.activeSlot != nil || state.pendingSlot != nil
    }
  }

  @discardableResult
  public func rollbackIfNeeded() throws -> RollbackResult {
    try withLock {
      let state = try store.readStateStrict()
      guard try watchdog.requiresRollback() else {
        return noOp(decision: .noAction, reason: .notRequired, state: state)
      }
      return try applyDecision(
        plan: try interruptedTransition(state) ?? decideTarget(state),
        trigger: .watchdogRequired
      )
    }
  }

  @discardableResult
  public func rollbackToPrevious() throws -> RollbackResult {
    try withLock {
      let state = try store.readStateStrict()
      let plan = try interruptedTransition(state) ?? decideTarget(state)
      let reason: RollbackReason
      if plan.previousMissing {
        reason = .previousMissing
      } else if plan.previousBundleMissing {
        reason = .previousBundleMissing
      } else {
        reason = .explicitPrevious
      }
      return try applyDecision(plan: plan, trigger: reason)
    }
  }

  @discardableResult
  public func rollbackToEmbedded() throws -> RollbackResult {
    try withLock {
      try applyDecision(
        plan: TargetPlan(
          decision: .rollbackToEmbedded,
          toSlotId: nil,
          previousMissing: false,
          previousBundleMissing: false
        ),
        trigger: .explicitEmbedded
      )
    }
  }

  private struct TargetPlan {
    var decision: RollbackDecision
    var toSlotId: String?
    var previousMissing: Bool
    var previousBundleMissing: Bool
  }

  /// A previous call may have moved the pointers and then failed to reset the watchdog. The
  /// recorded target then matches `state` exactly, and choosing again would demote the restored
  /// slot (its `previousSlot` is already cleared).
  private func interruptedTransition(_ state: BundleState) throws -> TargetPlan? {
    guard let recorded = try watchdog.currentState().rollbackTarget else { return nil }
    let target: String? = recorded.isEmpty ? nil : recorded
    guard state.activeSlot == target, state.pendingSlot == nil, state.previousSlot == nil else {
      return nil
    }
    return TargetPlan(
      decision: target == nil ? .rollbackToEmbedded : .rollbackToPrevious,
      toSlotId: target,
      previousMissing: false,
      previousBundleMissing: false
    )
  }

  private func decideTarget(_ state: BundleState) -> TargetPlan {
    guard let previous = state.previousSlot else {
      return TargetPlan(
        decision: .rollbackToEmbedded,
        toSlotId: nil,
        previousMissing: true,
        previousBundleMissing: false
      )
    }
    if !store.slotExists(previous) || !store.hasCommittedBundle(previous) {
      return TargetPlan(
        decision: .rollbackToEmbedded,
        toSlotId: nil,
        previousMissing: false,
        previousBundleMissing: true
      )
    }
    return TargetPlan(
      decision: .rollbackToPrevious,
      toSlotId: previous,
      previousMissing: false,
      previousBundleMissing: false
    )
  }

  private func usablePrevious(_ state: BundleState) -> String? {
    guard let previous = state.previousSlot else { return nil }
    return store.slotExists(previous) && store.hasCommittedBundle(previous) ? previous : nil
  }

  private func applyDecision(plan: TargetPlan, trigger: RollbackReason) throws -> RollbackResult {
    let before = try store.readStateStrict()
    let from = before.activeSlot
    let rejected = try rejectedAfter(before)
    let already =
      before.activeSlot == plan.toSlotId &&
      before.pendingSlot == nil &&
      before.previousSlot == nil

    if already {
      // The failed slot can be gone from state.json while the pointers are already at the target.
      if rejected != before.rejectedReleases {
        var next = before
        next.rejectedReleases = rejected
        try store.saveState(next)
      }
      // Still clear watchdog if it was asking for rollback or a transition is unacknowledged.
      if try watchdog.requiresRollback() || watchdog.currentState().rollbackTarget != nil {
        _ = try watchdog.reset()
      }
      return RollbackResult(
        performed: false,
        decision: plan.decision,
        reason: .alreadyAtTarget,
        fromSlotId: from,
        toSlotId: plan.toSlotId,
        activeSlotAfter: before.activeSlot,
        pendingCleared: true
      )
    }

    // Two durable writes: record the target first, so that a retry after a partial failure
    // does not decide again.
    try watchdog.beginRollback(targetSlotId: plan.toSlotId)

    // Single atomic state.json replace. The failed slot stays on disk, unreferenced.
    var next = before
    next.activeSlot = plan.toSlotId
    next.pendingSlot = nil
    next.previousSlot = nil
    next.rejectedReleases = rejected
    try store.saveState(next)
    _ = try watchdog.reset()

    let reason: RollbackReason
    if (trigger == .watchdogRequired || trigger == .explicitPrevious) && plan.previousMissing {
      reason = .previousMissing
    } else if (trigger == .watchdogRequired || trigger == .explicitPrevious) && plan.previousBundleMissing {
      reason = .previousBundleMissing
    } else {
      reason = trigger
    }

    return RollbackResult(
      performed: true,
      decision: plan.decision,
      reason: reason,
      fromSlotId: from,
      toSlotId: plan.toSlotId,
      activeSlotAfter: plan.toSlotId,
      pendingCleared: true
    )
  }

  /// The rejected list to store with this transition. Uses only what `state.json` recorded at
  /// staging time; with no record, the rollback goes ahead and rejects nothing. Only the slot the
  /// watchdog names is rejected: after an interrupted rollback the active slot is the good one.
  private func rejectedAfter(_ state: BundleState) throws -> [String] {
    guard try watchdog.requiresRollback() else { return state.rejectedReleases }
    guard let failed = try watchdog.currentState().bootSlot, let hash = state.slotReleases[failed], !state.rejectedReleases.contains(hash) else {
      return state.rejectedReleases
    }
    return OtaStateCodec.sanitizeRejected(state.rejectedReleases + [hash])
  }

  private func noOp(decision: RollbackDecision, reason: RollbackReason, state: BundleState) -> RollbackResult {
    RollbackResult(
      performed: false,
      decision: decision,
      reason: reason,
      fromSlotId: state.activeSlot,
      toSlotId: state.activeSlot,
      activeSlotAfter: state.activeSlot,
      pendingCleared: false
    )
  }

  private func withLock<T>(_ body: () throws -> T) rethrows -> T {
    lock.lock()
    defer { lock.unlock() }
    return try body()
  }
}
