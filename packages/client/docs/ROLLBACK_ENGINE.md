# Rollback Engine — Design Notes

> Milestone: **MS3** — Rollback Engine only.  
> Watchdog detects failure; this module **performs** pointer recovery.

Sources:

- Android: `packages/client/android/src/main/java/com/rnota/rollback/`
- iOS: `packages/client/ios/RNOta/Rollback/`

---

## Responsibility

| Module | Role |
|---|---|
| Watchdog | Sets `requiresRollback()` via `boot.json` |
| **Rollback Engine** | Flips `state.json` pointers through Bundle Store APIs |
| Bundle Store | Owns atomic `state.json` |
| Resolver | Unchanged — reads whatever is active next launch |

Never deletes slots. Never runs GC. Never edits files outside Store APIs.

---

## Algorithm

```
rollbackIfNeeded():
  if !watchdog.requiresRollback() → NO_ACTION / NOT_REQUIRED
  else apply (interrupted transition, else decideTarget(readStateStrict()))

decideTarget(state):
  if previousSlot usable (dir + bundle.hbc) → ROLLBACK_TO_PREVIOUS
  else → ROLLBACK_TO_EMBEDDED

apply(target):
  watchdog.beginRollback(target)      // boot.json
  saveState({                         // state.json
    activeSlot: target,
    pendingSlot: null,
    previousSlot: null,
    rejectedReleases: …               // plus the failed release, if the watchdog asked
  })
  // failed slot files remain on disk (unreferenced)
  watchdog.reset()                    // boot.json, clears the recorded target
```

---

## Partial failures

`state.json` and `boot.json` are two files, so a rollback is two durable transitions that cannot be
atomic together. Without a record, a retry after "pointers moved, watchdog not reset" would see
`previousSlot == null` and demote the slot it had just restored to embedded.

The engine therefore records the target through `BootWatchdog.beginRollback` **before** moving the
pointers. A later call treats the transition as already applied when the recorded target matches the
state exactly (`activeSlot == target`, no pending, no previous): it only resets the watchdog and
returns `ALREADY_AT_TARGET`. Otherwise it decides from the current state as usual, so a stale
record never protects a newer update.

| Failure | On disk | Next call |
|---|---|---|
| Recording the target fails | unchanged | full rollback |
| `saveState` fails | old pointers + recorded target | full rollback |
| Crash after the pointers moved, or `reset` fails | new pointers + recorded target | reset only |

Each row has a fault-injection test on both platforms (`RollbackRetryTest`, `RollbackRetryTests`).
The engine still writes only through Bundle Store and Boot Watchdog APIs.

---

## Rejected releases

When the watchdog requires a rollback, the failed release's manifest payload hash is added to
`rejectedReleases` in the same `state.json` write that moves the pointers, so it is never staged
again under this binary ([state-json.md](../../../docs/specs/state-json.md)).

- The hash is recorded in `slotReleases` when the release is staged. A rollback reads nothing from
  the slot, so a damaged or missing manifest makes no difference.
- With no recorded hash, the rollback goes ahead and rejects nothing.
- Only the slot named in `boot.json` (`bootSlot`) is rejected.
- An explicit retreat rejects nothing. If the watchdog already requires a rollback at that moment,
  the release has failed and is rejected.
- A false rollback is undone by publishing again: a new `sequence` gives a new hash.

## Unreadable `state.json`

Every call below throws when the file exists but cannot be read, and changes neither `state.json`
nor `boot.json`. A lenient read would look like "already at the embedded bundle", and the engine
would reset the watchdog while the bad slot is still active. A missing or corrupt file still counts
as empty.

## Public API

| Method | Behavior |
|---|---|
| `currentRollbackDecision()` | Read-only advice from watchdog + store |
| `canRollback()` | Previous usable **or** active/pending can be cleared |
| `rollbackIfNeeded()` | Act only when watchdog requires |
| `rollbackToPrevious()` | Explicit previous (or embedded if unusable) |
| `rollbackToEmbedded()` | Explicit clear to embedded |

In a running app call the Boot Coordinator's methods of the same names. The engine takes no lock
and does not cancel a running install.

---

## State transition example

Before (failed OTA):

```json
{ "activeSlot": "bad", "pendingSlot": null, "previousSlot": "good" }
```

After `rollbackIfNeeded()`:

```json
{ "activeSlot": "good", "pendingSlot": null, "previousSlot": null }
```

`slots/bad/` still exists on disk.

---

## Invariants

1. All `state.json` writes go through `BundleStore.saveState` (atomic).
2. No `deleteSlot` / `garbageCollect` in this module.
3. Idempotent: already at target → `performed=false`, `ALREADY_AT_TARGET`.
4. After a performed/handled watchdog rollback, watchdog is `reset()` so the signal clears.
5. An interrupted rollback finishes with its original target.

---

## Running tests

```powershell
cd packages\client\store-jvm
.\gradlew.bat test
```

```bash
cd packages/client && swift test
```
