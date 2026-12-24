# state.json — Schema v2

> Normative spec for the OTA pointer file. Implemented by
> `packages/client/android/.../store/` (Kotlin) and
> `packages/client/ios/RNOta/Store/` (Swift). Changes require a schemaVersion bump and an entry here.

## Location

`<app-data>` is a directory that backups skip: `noBackupFilesDir` on Android, and on iOS
Application Support with the OTA directory marked as excluded.

`<app-data>/ota/state.json` — written only by the Bundle Store (M2) via atomic replace; read by the store and by the boot-path resolver (M1).

## Schema

```json
{
  "schemaVersion": 2,
  "installedBinaryVersion": "8:2.4.0+57/1.0.0",
  "activeSlot": "rel-a1b2c3",
  "pendingSlot": null,
  "previousSlot": null,
  "highestStagedSequence": 42,
  "rejectedReleases": "9f2c…64 hex…,0b7e…64 hex…",
  "slotReleases": "rel-a1b2c3=5d41…64 hex…"
}
```

| Field | Type | Meaning |
|---|---|---|
| `schemaVersion` | int, required | Version of this schema. A reader encountering a **greater** value must treat the file as unusable (app-downgrade case). |
| `installedBinaryVersion` | string \| null | Version name, build number and runtime version of the binary that wrote the state, as `<bytes of binary version>:<binary version>/<runtimeVersion>`. When it differs from the running binary, the boot coordinator (M6) clears all three slot references before resolving. |
| `activeSlot` | slot-id \| null | Slot the resolver boots. `null` → embedded bundle. |
| `pendingSlot` | slot-id \| null | Slot staged by M3; M6 moves it to `activeSlot` at the start of the next launch. **Never booted directly.** |
| `previousSlot` | slot-id \| null | Rollback target for M6: the last slot that confirmed a boot, or `null`. |

**slot-id format:** `[A-Za-z0-9][A-Za-z0-9._-]{0,63}` — no leading dot, no path separators. Anything else is treated as absent (defends against tampered/corrupt state pointing outside `slots/`).

### Release memory (added in v2)

| Field | Type | Meaning |
|---|---|---|
| `highestStagedSequence` | int \| null | Highest manifest `sequence` ever staged, 1 to 2^53 − 1. Only a higher one is staged again. Written in the same replace as `pendingSlot`. A rollback or retreat never lowers it. |
| `rejectedReleases` | string \| null | SHA-256 (64 lowercase hex) of the signed manifest payload of each release the watchdog rolled back, comma separated, oldest first, at most 20. |
| `slotReleases` | string \| null | `slot-id=hash` pairs, comma separated, sorted by slot id: the payload hash of each staged slot that can still run. A rollback reads the hash from here, never from the slot. |

The sequence mark is what blocks a release: a rejected hash covers its `sequence`, which is never
above the mark. The rejected list supplies the reason, so that the refusal can be reported as
"rolled back" rather than as an old release.

A binary update clears all three with the slot references. A value that cannot be used is dropped
on its own; it does not make the file invalid. A v1 file loads with the three fields empty and is
rewritten as v2. A library that only knows v1 treats a v2 file as unusable and boots embedded.

## Invariants

1. Every non-null slot reference points to a **committed** slot directory (`slots/<id>/` containing `bundle.hbc`). Enforced at write time by the store; verified at read time by recovery.
2. The file is only ever replaced whole: write `state.json.tmp` → `fsync` → `rename(2)` over `state.json` → `fsync` parent dir. Readers can only observe old or new content.
3. `schemaVersion` increases monotonically across library versions; fields are only ever added, never repurposed.

## Failure semantics

| Condition | Resolver (M1, boot path) | Store (M2, recovery) |
|---|---|---|
| File missing | embedded bundle | write `EMPTY` state |
| Invalid JSON / no schemaVersion | embedded bundle | atomic reset to `EMPTY` |
| `schemaVersion` > supported | embedded bundle | atomic reset to `EMPTY` (newer state is unusable by an older binary by definition) |
| Referenced slot missing on disk | embedded bundle | drop the dangling reference, rewrite |
| File exists but cannot be read | embedded bundle | fail with an I/O error; file left unchanged (a due rollback stays due) |
| Invalid slot-id string | treated as `null` reference | dropped on rewrite |

Resetting a missing or corrupt file also loses the release memory.

Both readers converge on the same behavior: **a broken pointer is indistinguishable from no pointer**, and the embedded bundle always boots.
