# Boot Lifecycle — Design Notes

> Connects the Bundle Store, Resolver, Watchdog and Rollback Engine for one launch.  
> No TurboModule yet: nothing calls this in a running app.

Sources:

- Android: `packages/client/android/src/main/java/com/rnota/boot/BootCoordinator.kt`
- iOS: `packages/client/ios/RNOta/Boot/BootCoordinator.swift`

---

## Host contract

Apps do not do this themselves: the [Runtime](RUNTIME.md) keeps this contract.

1. Call `prepareLaunch()` once for every JavaScript instance (cold start and reload), before
   loading the bundle. Load the returned path, or the embedded bundle.
2. Send that instance's `notifyAppReady` to the **same** coordinator object, with the
   `launchCount` read while the instance runs. Every `prepareLaunch` raises it, and a smaller one is
   refused, so an instance that is being reloaded cannot confirm the release that replaces it.
3. Pass an `isBackground` answer to `prepareLaunch`, true only when nobody can see the app, and
   call `becameVisible()` whenever the app comes on screen. See [Background starts](#background-starts).
4. Configure the Bundle Store with the running binary's version (`installedBinaryVersion`).
   Without it, store-binary updates are not detected.

---

## `prepareLaunch()`

```
1. store.loadState()                    // recovery: drop dangling references
2. binary version changed?              // yes → forget OTA pointers, boot history, release memory
3. rollback.rollbackIfNeeded()          // left over from an earlier launch
4. promote pendingSlot → activeSlot     // one atomic state.json replace
5. resolver.resolve()
6. OTA only: watchdog.beginBoot(slot)   // recorded before the path is returned
     rollback required → roll back, resolve again, record the restored slot
     background start  → record nothing; becameVisible() does it
```

It never throws. On Android that includes `LinkageError`, which is what a class or method missing
from an old Android version raises; other errors, such as `OutOfMemoryError`, still propagate.

## Promotion and `previousSlot`

`previousSlot` is only ever a slot that confirmed:

| Active slot before promotion | New `previousSlot` |
|---|---|
| none (embedded) | none |
| confirmed (`boot.json` `confirmedSlot`) | that slot |
| never confirmed | unchanged (last known good) |

A newly promoted slot starts with zero failures, because `boot.json` records which slot its
counters belong to (`bootSlot`). Staging the slot that is already active only clears `pendingSlot`.

## Background starts

A service, a broadcast, a job or an iOS background launch can start JavaScript with nothing on
screen, and the process may end before `notifyAppReady`. Counted, two of those would roll back a good
release. So only starts that can be seen are counted: when in doubt, a start counts.

- A background start loads the same bundle. Recovery, a rollback that is already due and the
  promotion of a staged release happen as usual, but no boot attempt is opened.
- `notifyAppReady` writes nothing and returns false; that it was called is remembered.
- `becameVisible()` opens the attempt. If `notifyAppReady` had been called it confirms at once,
  unless opening the attempt has just made a rollback due.
- An earlier counted start that never confirmed is still counted, once, by the next attempt.
- After an explicit rollback the running release is off trial, and `becameVisible()` records nothing.

## `notifyAppReady()`

Confirms the slot this coordinator launched. It returns `false` and writes nothing after an
embedded launch, for a background start that has not been seen, or when a rollback has happened
since the launch. It throws if the
confirmation cannot be written.

## Retreats and staging

Every change to the slot pointers happens under the coordinator's lock: launches, retreats and the
installer's staging step. Keep one coordinator per process.

`rollbackToEmbedded()` and `rollbackToPrevious()` cancel a running install first, so that it cannot
stage a release afterwards. They do not wait for it. Slots launched in this process are not deleted
until the process ends. Lock order: [INSTALLER.md](INSTALLER.md).

## When something fails

| Failure | Result |
|---|---|
| `state.json` exists but cannot be read | embedded; `boot.json` unchanged, so a due rollback stays due |
| `boot.json` exists but cannot be read, at any point | embedded; the file is not written, even for a slot confirmed before |
| Binary-update invalidation cannot be written | embedded; retried next launch |
| Rollback cannot be written | embedded; retried next launch |
| Promotion cannot be written | current active slot runs; update stays staged |
| Attempt cannot be recorded, slot never confirmed | embedded |
| Attempt cannot be recorded, slot confirmed before | that slot runs |
| A platform class or method is missing (Android `LinkageError`) | embedded |

## Known limits

- With the default `maxFailedAttempts = 2`, a slot gets two unconfirmed launches and the third
  rolls it back. A user who closes the app twice before it is ready causes a false rollback;
  exit-reason APIs are not consulted yet.
- A rolled-back release is remembered by its manifest hash and refused. See
  [BUNDLE_STORE.md](BUNDLE_STORE.md).
- A new binary with an unchanged version string is not detected.
- A rollback that is due also drops a staged update; it has to be staged again.
