package com.rnota.boot

import com.rnota.store.BundleState
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.locks.ReentrantLock

/** One install at a time. [files] also serialises start-up cleanup with an install. */
internal class InstallGate {
  val installing = AtomicBoolean()
  val files = ReentrantLock()
}

internal class InstallSnapshot(
  val state: BundleState,
  val launchedSlots: Set<String>,
  val rollbackDue: Boolean,
)

internal enum class CommitRefusal {
  CANCELLED,
  ROLLBACK_PENDING,
}
