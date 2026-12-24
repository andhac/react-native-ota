package com.rnota.rollback

import com.rnota.store.BundleState
import com.rnota.store.BundleStore
import com.rnota.store.OtaStateCodec
import com.rnota.watchdog.BootWatchdog
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/**
 * M6 companion — Rollback Engine.
 *
 * Performs pointer flips on [BundleStore] when [BootWatchdog] reports failure
 * (or when an explicit rollback API is called). Never deletes slots or runs GC.
 *
 * A release the watchdog condemned is added to the rejected list in the same `state.json` write
 * that moves the pointers. An explicit retreat rejects nothing.
 *
 * Uses only Bundle Store APIs for `state.json`. Every call throws when that file exists but
 * cannot be read: an unreadable state must not be mistaken for one that is already rolled back.
 */
internal class RollbackEngine(
  private val store: BundleStore,
  private val watchdog: BootWatchdog,
) {
  private val lock = ReentrantLock()

  /**
   * Advises the next recovery action based on watchdog + store pointers.
   * Does not mutate anything.
   */
  fun currentRollbackDecision(): RollbackDecision =
    lock.withLock {
      if (!watchdog.requiresRollback()) {
        return RollbackDecision.NO_ACTION
      }
      val state = store.readStateStrict()
      if (interruptedTransition(state) != null) {
        return RollbackDecision.NO_ACTION
      }
      decideTarget(state).decision
    }

  /**
   * True when there is a recoverable OTA posture:
   * usable previous slot, or a non-null active slot that can be cleared to embedded.
   */
  fun canRollback(): Boolean =
    lock.withLock {
      val state = store.readStateStrict()
      usablePrevious(state) != null || state.activeSlot != null || state.pendingSlot != null
    }

  /**
   * If the watchdog requires rollback, apply [currentRollbackDecision] and reset the watchdog.
   * If the watchdog reports success / no requirement → no-op.
   */
  fun rollbackIfNeeded(): RollbackResult =
    lock.withLock {
      if (!watchdog.requiresRollback()) {
        return@withLock noOp(
          decision = RollbackDecision.NO_ACTION,
          reason = RollbackReason.NOT_REQUIRED,
          state = store.readStateStrict(),
        )
      }
      val state = store.readStateStrict()
      applyDecision(
        plan = interruptedTransition(state) ?: decideTarget(state),
        trigger = RollbackReason.WATCHDOG_REQUIRED,
      )
    }

  /** Explicitly activate previous (or embedded if previous unusable). */
  fun rollbackToPrevious(): RollbackResult =
    lock.withLock {
      val state = store.readStateStrict()
      val plan = interruptedTransition(state) ?: decideTarget(state)
      val reason =
        when {
          plan.previousMissing -> RollbackReason.PREVIOUS_MISSING
          plan.previousBundleMissing -> RollbackReason.PREVIOUS_BUNDLE_MISSING
          plan.decision == RollbackDecision.ROLLBACK_TO_PREVIOUS -> RollbackReason.EXPLICIT_PREVIOUS
          else -> RollbackReason.EXPLICIT_PREVIOUS
        }
      applyDecision(plan = plan, trigger = reason)
    }

  /** Explicitly clear active/pending → embedded. Keeps slot files on disk. */
  fun rollbackToEmbedded(): RollbackResult =
    lock.withLock {
      applyDecision(
        plan =
          TargetPlan(
            decision = RollbackDecision.ROLLBACK_TO_EMBEDDED,
            toSlotId = null,
            previousMissing = false,
            previousBundleMissing = false,
          ),
        trigger = RollbackReason.EXPLICIT_EMBEDDED,
      )
    }

  // region internals

  private data class TargetPlan(
    val decision: RollbackDecision,
    val toSlotId: String?,
    val previousMissing: Boolean,
    val previousBundleMissing: Boolean,
  )

  /**
   * A previous call may have moved the pointers and then failed to reset the watchdog. The
   * recorded target then matches [state] exactly, and choosing again would demote the restored
   * slot (its `previousSlot` is already cleared).
   */
  private fun interruptedTransition(state: BundleState): TargetPlan? {
    val recorded = watchdog.currentState().rollbackTarget ?: return null
    val target = recorded.ifEmpty { null }
    if (state.activeSlot != target || state.pendingSlot != null || state.previousSlot != null) {
      return null
    }
    return TargetPlan(
      decision =
        if (target == null) {
          RollbackDecision.ROLLBACK_TO_EMBEDDED
        } else {
          RollbackDecision.ROLLBACK_TO_PREVIOUS
        },
      toSlotId = target,
      previousMissing = false,
      previousBundleMissing = false,
    )
  }

  private fun decideTarget(state: BundleState): TargetPlan {
    val previous = state.previousSlot
    if (previous == null) {
      return TargetPlan(
        decision = RollbackDecision.ROLLBACK_TO_EMBEDDED,
        toSlotId = null,
        previousMissing = true,
        previousBundleMissing = false,
      )
    }
    if (!store.slotExists(previous) || !store.hasCommittedBundle(previous)) {
      return TargetPlan(
        decision = RollbackDecision.ROLLBACK_TO_EMBEDDED,
        toSlotId = null,
        previousMissing = false,
        previousBundleMissing = true,
      )
    }
    return TargetPlan(
      decision = RollbackDecision.ROLLBACK_TO_PREVIOUS,
      toSlotId = previous,
      previousMissing = false,
      previousBundleMissing = false,
    )
  }

  private fun usablePrevious(state: BundleState): String? {
    val previous = state.previousSlot ?: return null
    return if (store.slotExists(previous) && store.hasCommittedBundle(previous)) previous else null
  }

  private fun applyDecision(
    plan: TargetPlan,
    trigger: RollbackReason,
  ): RollbackResult {
    val before = store.readStateStrict()
    val from = before.activeSlot
    val rejected = rejectedAfter(before)
    val already =
      before.activeSlot == plan.toSlotId &&
        before.pendingSlot == null &&
        before.previousSlot == null

    if (already) {
      // The failed slot can be gone from state.json while the pointers are already at the target.
      if (rejected != before.rejectedReleases) {
        store.saveState(before.copy(rejectedReleases = rejected))
      }
      // Still clear watchdog if it was asking for rollback or a transition is unacknowledged.
      if (watchdog.requiresRollback() || watchdog.currentState().rollbackTarget != null) {
        watchdog.reset()
      }
      return RollbackResult(
        performed = false,
        decision = plan.decision,
        reason = RollbackReason.ALREADY_AT_TARGET,
        fromSlotId = from,
        toSlotId = plan.toSlotId,
        activeSlotAfter = before.activeSlot,
        pendingCleared = true,
      )
    }

    // Two durable writes: record the target first, so that a retry after a partial failure
    // does not decide again.
    watchdog.beginRollback(plan.toSlotId)

    // Single atomic state.json replace via Store API — never edit files directly.
    // Failed slot remains on disk; previous pointer cleared (quarantine by unreference).
    store.saveState(
      before.copy(
        activeSlot = plan.toSlotId,
        pendingSlot = null,
        previousSlot = null,
        rejectedReleases = rejected,
      ),
    )

    watchdog.reset()

    val reason =
      when {
        trigger == RollbackReason.WATCHDOG_REQUIRED && plan.previousMissing ->
          RollbackReason.PREVIOUS_MISSING
        trigger == RollbackReason.WATCHDOG_REQUIRED && plan.previousBundleMissing ->
          RollbackReason.PREVIOUS_BUNDLE_MISSING
        trigger == RollbackReason.EXPLICIT_PREVIOUS && plan.previousMissing ->
          RollbackReason.PREVIOUS_MISSING
        trigger == RollbackReason.EXPLICIT_PREVIOUS && plan.previousBundleMissing ->
          RollbackReason.PREVIOUS_BUNDLE_MISSING
        else -> trigger
      }

    return RollbackResult(
      performed = true,
      decision = plan.decision,
      reason = reason,
      fromSlotId = from,
      toSlotId = plan.toSlotId,
      activeSlotAfter = plan.toSlotId,
      pendingCleared = true,
    )
  }

  /**
   * The rejected list to store with this transition. Uses only what `state.json` recorded at
   * staging time; with no record, the rollback goes ahead and rejects nothing. Only the slot the
   * watchdog names is rejected: after an interrupted rollback the active slot is the good one.
   */
  private fun rejectedAfter(state: BundleState): List<String> {
    if (!watchdog.requiresRollback()) {
      return state.rejectedReleases
    }
    val failed = watchdog.currentState().bootSlot
    val hash = failed?.let { state.slotReleases[it] } ?: return state.rejectedReleases
    if (hash in state.rejectedReleases) {
      return state.rejectedReleases
    }
    return OtaStateCodec.sanitizeRejected(state.rejectedReleases + hash)
  }

  private fun noOp(
    decision: RollbackDecision,
    reason: RollbackReason,
    state: BundleState,
  ): RollbackResult =
    RollbackResult(
      performed = false,
      decision = decision,
      reason = reason,
      fromSlotId = state.activeSlot,
      toSlotId = state.activeSlot,
      activeSlotAfter = state.activeSlot,
      pendingCleared = false,
    )

  // endregion
}
