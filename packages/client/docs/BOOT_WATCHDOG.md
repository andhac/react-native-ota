# Boot Watchdog (M6) — Design Notes

> Milestone: **MS2** — Boot Watchdog only.  
> Does **not** perform rollback, RN host wiring, or TurboModules.
> [BOOT_LIFECYCLE.md](BOOT_LIFECYCLE.md) describes how it is driven during a launch.

Sources:

- Android: `packages/client/android/src/main/java/com/rnota/watchdog/`
- iOS: `packages/client/ios/RNOta/Watchdog/`

---

## Responsibility

Decide whether the **current / previous** launch completed healthily, using only `boot.json`.

| Owns | Does not own |
|---|---|
| `boot.json` lifecycle | `state.json` / slots (Bundle Store) |
| Incomplete-boot detection | Choosing which bundle to load (Resolver) |
| `requiresRollback()` signal | Actually flipping slots / deleting packages (Manager later) |

---

## Lifecycle

```
cold start
  → Resolver picks bundle (unchanged)
  → Watchdog.beginBoot()          // status = pending, bootAttempt++
  → app runs…
  → Watchdog.markBootSuccessful() // status = confirmed

If markBootSuccessful never runs:
  next beginBoot()
    → consecutiveFailures++
    → if failures >= maxFailedAttempts (default 2)
         status = rollback_required
    → Manager (future) reads requiresRollback() and flips Store pointers
```

---

## boot.json (schema v1)

```json
{
  "schemaVersion": 1,
  "bootAttempt": 5,
  "lastSuccessfulBoot": 4,
  "status": "pending",
  "consecutiveFailures": 1,
  "lastFailureReason": "incomplete_boot"
}
```

| Field | Meaning |
|---|---|
| `bootAttempt` | Monotonic counter of `beginBoot` calls |
| `lastSuccessfulBoot` | `bootAttempt` value at last success |
| `status` | `idle` \| `pending` \| `confirmed` \| `rollback_required` |
| `consecutiveFailures` | Incomplete boots since last success |
| `lastFailureReason` | Diagnostics |
| `rollbackTarget` | Optional. Present while a rollback is unacknowledged: slot id, or `""` for embedded |
| `bootSlot` | Optional. Slot the attempt and failure counters belong to |
| `confirmedSlot` | Optional. Last slot that confirmed a successful boot |

Writes are atomic: `boot.json.tmp` → fsync → rename (same `FileIo` as the Store).

Empty `{}` placeholders created by Bundle Store initialize are treated as empty watchdog state.

---

## API (sync)

`beginBoot`, `markBootSuccessful`, `beginRollback` and `reset` are internal to the library: they
are called under the Boot Coordinator's lock.

| Method | Behavior |
|---|---|
| `beginBoot(slotId?)` | Start attempt; detect incomplete prior pending. A different `slotId` than recorded starts from zero failures |
| `markBootSuccessful()` | Confirm current attempt |
| `currentStatus()` | Current `BootStatus` |
| `requiresRollback()` | `true` iff `rollback_required` |
| `beginRollback(targetSlotId)` | Record a rollback target before the Rollback Engine moves pointers |
| `reset(forgetConfirmed = false)` | Clear to idle / zeros, including `rollbackTarget` and `bootSlot`; keeps `confirmedSlot` unless asked (does not touch Store) |

---

## Invariants

1. Watchdog **never** edits `state.json`, `activeSlot`, `pendingSlot`, or slot directories.
2. Corrupt / missing / future-schema `boot.json` → behave as empty (read path); next write persists a valid file.
   A file that **exists but cannot be read** is different: every call, including the status reads,
   throws `BootStateUnreadableException` (iOS: `BootStateUnreadableError`) and nothing is written.
3. Default `maxFailedAttempts = 2` (ARCHITECTURE.md M6).
4. Deterministic: same file bytes → same `requiresRollback()` / status.
5. `rollbackTarget` survives `beginBoot()` for the same slot and is cleared by `markBootSuccessful()`, `reset()` and a `beginBoot()` for a different slot.
6. `confirmedSlot` is dropped when that slot reaches `rollback_required`.

---

## Examples

**Healthy**

```
beginBoot → pending (1)
markBootSuccessful → confirmed (lastSuccessfulBoot=1)
```

**Crash loop**

```
beginBoot → pending (1)          // crash
beginBoot → pending (2), failures=1
beginBoot → rollback_required (3), failures=2
requiresRollback() == true
// Manager later: flip Store + watchdog.reset() or markBootSuccessful after recovery boot
```

---

## Running tests

```powershell
cd packages\client\store-jvm
.\gradlew.bat test
```

```bash
cd packages/client && swift test
```
