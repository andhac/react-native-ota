# Installer — Design Notes

> The native part of M3: takes one offered release and stages it for the next launch.\
> No TurboModule, JavaScript manager or app hooks yet: nothing calls this in a running app.

Sources:

- Android: `packages/client/android/src/main/java/com/rnota/installer/`
- iOS: `packages/client/ios/RNOta/Installer/`

---

## Inputs

`ReleaseOffer`, as the server sent it. Nothing in it is trusted until verified.

| Field | Meaning |
|---|---|
| `id` | Release id; also the slot name |
| `manifest` | The exact text of `manifest.json` |
| `signature` | Base64 Ed25519 signature |
| `packageUrl` | Where to download `package.zip` |

`InstallerConfig` **comes from the app's native build configuration, never from JavaScript.**
JavaScript can itself be an OTA bundle, so it must not choose what is trusted. In an app the
[Runtime](RUNTIME.md) reads it and creates the installer.

| Field | Default |
|---|---|
| `trustedPublicKeys` (raw 32-byte Ed25519) | required |
| `runtimeVersion` | required |
| `maxPackageSize` | 200 MiB |
| `maxExtractedSize` | 512 MiB |
| `freeSpaceReserve` | 50 MiB |
| `allowInsecureHttp` | `false`; development and tests only |
| `insecureHttpLoopbackOnly` | `true`; plain HTTP, if allowed, only to the device itself |
| `minimumSequence` | none; the lowest sequence this binary accepts (equal is allowed) |

## Caller contract

The installer is internal to the library; the [Runtime](RUNTIME.md) is its caller.

1. Create one installer for the process's `BootCoordinator`. It uses the coordinator's Bundle Store.
2. Call `install(offer, cancellation, onProgress)` off the main thread. It blocks and never throws.
3. Retreat through the coordinator's `rollbackToEmbedded()` / `rollbackToPrevious()`. The Rollback
   Engine and the Bundle Store's pointer writers are internal.
4. Put the OTA directory where backups do not reach it (see [Storage and backup](#storage-and-backup)).

---

## Order

| # | Step |
|---|---|
| 1 | Claim the install; a second request is refused at once |
| 2 | Verify the manifest signature, release id and runtime version. Nothing is written before this |
| 3 | Refuse early, without any network request (below) |
| 4 | Remove unused slots and other releases' downloads, then download to `downloads/<id>/` |
| 5 | Check the whole package against the signed size and SHA-256 |
| 6 | Unpack into `staging/<id>/` |
| 7 | Write `manifest.json` (the accepted bytes) and `manifest.json.sig`; sync files and directories |
| 8 | `verifySlot` on `staging/<id>/` |
| 9 | Rename to `slots/<id>/`; sync both parents |
| 10 | `stagePendingRelease`: pending pointer, sequence mark and release hash in one replace |
| 11 | Discard the download; remove unused slots |

Steps 9 and 10 run under the coordinator's lock, after checking again that the install was not
cancelled and that no rollback is due.

### Early refusals (step 3), in this order

1. The release is already active or pending: success, nothing to do. This comes first, because its
   sequence is not higher than the mark. `ALREADY_ACTIVE` says nothing about a different release
   that is still pending: that one will replace the active release at the next launch.
2. It was rolled back on this binary.
3. Its sequence is not higher than every one staged before, or is below `minimumSequence`.
4. Its id names the active, pending or previous slot, or one launched in this process.
5. The signed package or extracted size is over the limit.
6. A watchdog rollback is due. The rollback would drop what gets staged, and the sequence mark
   would then stop it being staged again.

### Free space

Before each download request the remaining bytes, the extracted size and `freeSpaceReserve` must
all fit. The downloader and extractor repeat their own checks.

---

## Results

| Code | When | Package kept for a retry |
|---|---|---|
| `STAGED` | Verified and waiting for the next launch | discarded |
| `ALREADY_PENDING`, `ALREADY_ACTIVE` | Nothing to do | — |
| `INSTALL_IN_PROGRESS` | Another install is running | — |
| `CANCELLED` | Cancelled, or a retreat happened | yes |
| `NOT_CONFIGURED` | No usable key, runtime version or limits | — |
| `INVALID_RELEASE` | Bad id, URL or manifest | — |
| `SIGNATURE_INVALID` | Missing, malformed or untrusted signature | — |
| `INCOMPATIBLE_RUNTIME` | Built for another runtime version | — |
| `STALE_RELEASE` | Sequence too low | — |
| `ROLLED_BACK_RELEASE` | Failed on this binary before | — |
| `RELEASE_IN_USE` | The id names a slot in use | — |
| `ROLLBACK_PENDING` | Restart the app first | yes |
| `TOO_LARGE` | Over the size limits | — |
| `INSUFFICIENT_SPACE` | Not enough free space, or the disk filled | yes |
| `INSECURE_URL` | Plain HTTP | — |
| `NETWORK` | Request failed; `httpStatus` is set when there is one. Also an HTML or text answer | yes |
| `PACKAGE_MISMATCH` | The bytes are not the signed package | no |
| `PACKAGE_INVALID` | The package does not unpack to what the manifest lists | no |
| `STORAGE_ERROR` | A read or write failed | yes |

`detail` is for logs and is not stable.

## Progress

`{ releaseId, phase, receivedBytes, totalBytes }`, with `phase` one of `DOWNLOADING`, `VERIFYING`,
`STAGING`. Byte counts are set only while downloading: the first chunk, then about every percent,
then the end. They can start above zero (a resumed download) and can go back (a restarted one).

## Cancel and retreat

- Cancel takes effect during the download and between steps. Hashing the package and unpacking are
  not interrupted; the cancel is seen right after. Once the release is being staged it does nothing.
- A retreat cancels the running install and moves the pointers at once. It does not wait for the
  install.

---

## Concurrency

Lock order: **install lock → coordinator lock → store and watchdog locks.** Never the reverse.

| Holder | Locks |
|---|---|
| `install` | install lock; the coordinator's only for short reads, renames and staging |
| Start-up cleanup | install lock (skips if an install holds it) |
| `prepareLaunch`, `notifyAppReady`, retreats | coordinator lock only |

- A launch reads the state, then saves the promotion. Staging takes the same lock, so neither can
  overwrite the other.
- A launch never waits for slow file work. Unused slots are renamed into `staging/` under the lock
  and deleted after it is released.

## Interruption

| Killed during | Left on disk | Next install |
|---|---|---|
| Steps 1–3 | nothing | starts over |
| Download | partial package | resumes it |
| Steps 5–8 | package, part of `staging/<id>/` | reuses the package without a request |
| Steps 9–10 | `slots/<id>/` with no pointer; it is never launched | removes it and unpacks again |
| Step 10 | old or new `state.json`, never a mix | stages it, or reports it pending |
| Step 11 | leftovers | removes them |

A slot no pointer names is never reused, whatever it holds.

## Cleanup

| When | Removes |
|---|---|
| Installer created (background thread) | everything in `staging/`; downloads of the active and pending releases |
| An install that passes step 3 | unused slots; downloads of other releases |
| After staging, or after a failure past step 5 | unused slots; `staging/<id>/` |

A slot is unused when it is not active, pending or previous **and** has not been launched in this
process: an earlier JavaScript instance may still be reading it. Cleanup failures are ignored and
retried next time.

---

## Storage and backup

Slots and `state.json` belong to one installation. A backup restored on another device must not
bring them.

- **iOS:** the installer marks the OTA directory as excluded from backup.
- **Android:** the [Runtime](RUNTIME.md) uses `File(context.noBackupFilesDir, "ota")`.

## Limits

- Kills are tested by copying the OTA directory at each step, not by ending a process.
- Installs have run in the [example app](../../../example) on an Android 17 phone and on the iOS
  simulator, including a stopped server and a cancel, both resumed. None on an Android emulator or
  an iPhone.
- Installs in two processes sharing one OTA directory are not supported.
