# JavaScript API — Design Notes

> `OtaClient` (M9) and the `RNOta` TurboModule under it.\
> Tried only in the example app, in release builds on one Android phone and on the iOS simulator:
> check, install with progress, cancel, `notifyAppReady`, both rollbacks, and the results `STAGED`,
> `ROLLED_BACK_RELEASE`, `STALE_RELEASE`, `SIGNATURE_INVALID`, `INCOMPATIBLE_RUNTIME`, `NETWORK` and
> `CANCELLED` (`ALREADY_PENDING` on Android only). The other results have run only in unit tests.
> Do not ship before the checks on an iPhone and older Android (see [RUNTIME.md](RUNTIME.md)).

Needs React Native 0.82 or later with the New Architecture. The app also wires the bundle it loads
and sets its public key and runtime version: see [RUNTIME.md](RUNTIME.md).

---

## Use

```ts
import { OtaClient } from 'react-native-ota';

OtaClient.configure({
  serverUrl: 'https://ota.example.com',
  appId: 'my-app',
  channel: 'production',
});

// In the root component: runs after the first screen has rendered.
useEffect(() => {
  void OtaClient.sync(); // confirms this release, then fetches the next one
}, []);
```

Or step by step:

```ts
await OtaClient.notifyAppReady();

const found = await OtaClient.checkForUpdate();
if (found.action === 'update') {
  const controller = new AbortController();
  const result = await OtaClient.install(found.release, {
    onProgress: ({ phase, receivedBytes, totalBytes }) => {},
    signal: controller.signal,
  });
  // result.ok: the release starts at the next launch.
}
```

**Call `notifyAppReady`, or `sync`, after the first screen has rendered**, on every launch. A downloaded release
that never confirms is rolled back; one confirmed before it renders is kept although it may crash.

| Method                                     | Answer                                                                                                    |
| ------------------------------------------ | --------------------------------------------------------------------------------------------------------- |
| `configure`                                | the server, app, channel and, to have them, [usage reports](#usage-reports)                               |
| `checkForUpdate`                           | `none`, `update` or `rollback`                                                                            |
| `sync`                                     | what it did, see below                                                                                    |
| `applyUpdate`                              | true when JavaScript is about to reload into another release                                              |
| `markCriticalSection`                      | the function that ends the section                                                                        |
| `install`                                  | a code; rejects only if the bridge itself fails                                                           |
| `notifyAppReady`                           | false when there is nothing to confirm, as for the app's own bundle, or not yet, as in a background start |
| `rollbackToEmbedded`, `rollbackToPrevious` | whether anything changed; also cancels a running install                                                  |
| `getCurrentRelease`                        | what runs, what waits, runtime and binary version; null when OTA is off                                   |

## sync

`sync` is `notifyAppReady`, `checkForUpdate` and `install` in one call. It takes the `onProgress` and
`signal` of `install`, and `notifyAppReady: false` to leave the running release unconfirmed.

| `status`            | Meaning                                                                                                                                    |
| ------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| `upToDate`          | nothing newer to run                                                                                                                       |
| `staged`            | `releaseId` is verified; with `applying`, about to run, otherwise at the next launch. With `mandatory`, the release is required: see below |
| `rollbackRequested` | the server asks to retreat to `toRelease`; nothing is applied                                                                              |
| `checkFailed`       | `failure` as for `checkForUpdate`; offline is `NETWORK`                                                                                    |
| `installFailed`     | `result` is the install result that says why                                                                                               |
| `failed`            | the native module itself failed; `detail` is for logs                                                                                      |

It never rejects once `configure` has been called. If confirming fails, the run goes on and the
result has `confirmError`.

Calls made while one is running share it: one request and one install, with the `onProgress` and
`signal` of the call that started it. Each call decides the reload with its own `installMode` and
`applyNow` (see [Update rules](#update-rules)), and each that did not pass `notifyAppReady: false`
still confirms for itself, so a caller that opted out cannot keep another's release unconfirmed.

## Update rules

`sync` decides when a release it staged starts. `checkForUpdate` and `install` leave that to the
app.

| Install mode      | The staged release starts                                                                       |
| ----------------- | ----------------------------------------------------------------------------------------------- |
| `IMMEDIATE`       | at once: `sync` reloads JavaScript                                                              |
| `ON_NEXT_RESUME`  | when the app comes back after at least 5 minutes in the background (`minimumBackgroundSeconds`) |
| `ON_NEXT_RESTART` | at the next start                                                                               |

The mode is the release's `install_mode`, unless the app passes `installMode` or `applyNow: true`
(which means `IMMEDIATE`; `installMode` comes first). `applyNow: false` is the same as leaving it
out: to keep the server from reloading the app, pass `installMode: 'ON_NEXT_RESTART'`. A release
staged in any mode still starts at the next start.

A resume is noticed only while the JavaScript that called `sync` is running, which is all that is
needed: if the app was closed instead, its next start runs the release. Waking the app is not
enough, it must come back to the screen. A retreat, or another release from `install`, cancels the
reload that was still to come.

### Required releases

With `mandatory`, the library never reloads for the release, whatever the mode and the options. The
result says `staged` with `mandatory: true`, on this and every later `sync` while the release waits.
The app shows its own "please update" screen and calls `applyUpdate` from there; if that answers
false, ask the user to close and reopen the app. Keep the screen if a later `sync` cannot reach the
server (`checkFailed`).

A required release that does not install is a plain `installFailed`. Do not block the app for it:
there is nothing to apply.

### Critical sections

For work that a reload must not cut off, such as a payment:

```ts
const done = OtaClient.markCriticalSection();
try {
  await pay();
} finally {
  done();
}
```

While any section is open the library does not reload. `applyUpdate` answers false and is not tried
again later. A release in `IMMEDIATE` mode reloads when the last section ends, and `sync` answers
`applying: false` in the meantime. A resume during a section is passed over; the next one counts.
Calling `done` twice ends one section.

A section cannot stop the app's own reload, a crash, or a restart of the app, and any of those can
start the staged release. Nor can it recall a reload that was asked for just before it opened.

### What the server can do with these

`mandatory` and `install_mode` are **not** part of the signed manifest. Whoever controls the server's
answer, or an unencrypted connection to it, can make a properly signed release start earlier, or
mark it as required so that the app shows its update screen. It cannot make another release install.

## Usage reports

Anonymous reports of how releases fare. **Off unless the app turns them on**, by saying where they go:

```ts
OtaClient.configure({
  serverUrl: 'https://ota.example.com',
  appId: 'my-app',
  channel: 'production',
  reports: { url: 'https://ota.example.com/v1/device/events' },
});
```

`configure` is the only switch, and nothing about it is remembered between starts. **Call it once at
start-up with the right setting:** a call without `reports` turns them off and deletes what was
waiting and the client id. While they are off nothing is collected or sent, and no client id exists.
The address must be `https`; plain `http` is accepted for `localhost` and `127.0.0.1` only.

### Building without reports

A build of the app can switch reports off for good, with a
[native setting](RUNTIME.md#settings): `com.rnota.disableReports` in the Android manifest,
`RNOtaDisableReports` in Info.plist.

```xml
<meta-data android:name="com.rnota.disableReports" android:value="true" />
```

In such a build `configure` may still say `reports`: nothing is collected, stored or sent, no client
id is made, and what an earlier build kept is deleted at start-up. Updates work as before. The setting
is part of the app, so JavaScript delivered by an update cannot change it. It switches off this
library's reports only, not requests that the app's own code makes.

### What is sent

A `POST` of JSON, answered by any 2xx:

| Field                               | Holds                                                                                    |
| ----------------------------------- | ---------------------------------------------------------------------------------------- |
| `batch_id`                          | a random id; a batch that is sent again keeps it                                         |
| `client_id`                         | a random id of this installation, made from nothing about the device or its user         |
| `app_id`, `channel`, `platform`     | as configured, and `ios` or `android`                                                    |
| `runtime_version`, `binary_version` | the app build the events happened in                                                     |
| `events`                            | `type`, `release_id`, `at_offset_ms` (how long ago), `detail` (an install code, or null) |

There is nothing else: no free text, file path, address, user or device identifier. The client id is
not added to the update check. As with any request, the server sees the address it came from.

| `type`                           | When                                                                           |
| -------------------------------- | ------------------------------------------------------------------------------ |
| `offered`                        | a check offered the release                                                    |
| `download_started`, `downloaded` | its download began, and ended                                                  |
| `verify_failed`                  | it was refused as unsigned, altered or unfit for this app; `detail` says which |
| `staged`                         | it is verified and waiting                                                     |
| `installed`                      | the first start that found it running                                          |
| `confirmed`                      | it confirmed that it works; for a background start, maybe only at a later one  |
| `rolled_back`                    | it was staged and is gone                                                      |

Each type is reported once for a release. **`rolled_back` is inferred**, not told by the rollback
itself: the release is neither running nor waiting at a later start, and what runs is what ran when
it was staged, or the app's own bundle. It is not reported when the app asked for the retreat, a new
app build or runtime version dropped the release, or something else took its place; when in doubt,
nothing is reported. A release that could not be loaded at all reads the same as one rolled back, and
a rollback to a release without this code is not reported.

Reports wait in a small file that is left out of backups, at most 100 events, the oldest dropped
first. They go out when something new is recorded and at the next start, one request at a time, with
no timers. Reporting never delays or fails an update: a server or a file that fails is ignored. A
native half older than this JavaScript cannot keep them, and they stay off.

## When a change takes effect

An installed release, and a retreat, apply at the next launch unless the app or an update rule asks
for more.

- **Android:** at the next **process** start when the host is wired with `RNOta.bundleFile`, which
  asks for the bundle once per process. With `RNOta.reactHost` also at any reload of JavaScript.
- **iOS:** at the next start or reload.

A debug build downloads and stages releases but never launches them.

## Applying at once

The library reloads only for `applyUpdate()`, which the app calls after an `install` or a retreat,
and for a release that `sync` staged in `IMMEDIATE` or `ON_NEXT_RESUME` mode. JavaScript loads again
in the same process, into the staged release.

- Android needs the host from `RNOta.reactHost` (see [RUNTIME.md](RUNTIME.md)); iOS needs nothing
  beyond the usual `bundleURL`.
- The answer is false, and nothing happens, when there is nothing to apply, the host is not wired
  for it, a critical section is open, OTA is off, or in a debug build. The release then waits for the
  next launch.
- After true, the calling code stops soon. Do not rely on anything that follows.
- A reload is a launch: the new release has to call `notifyAppReady` (or `sync`), and one that
  crashes is rolled back like any other. The reload is its first attempt.
- The instance that asked can no longer confirm anything, so it cannot confirm the new release.
- A staged release is reloaded into once per process. If that launch could not switch to it, a
  second request answers false instead of reloading over and over.

Reload when the user will not lose anything: unsaved input and navigation state are gone.

## Checking

`checkForUpdate` calls `GET /v1/device/update` with the app, channel and platform, and the runtime
version, binary version and running release that native reports. It never rejects for the server or
the network: the answer is then `{ action: 'none', failure }`, where `failure` is `NETWORK` (also
after 30 seconds), `HTTP_STATUS`, `MALFORMED_RESPONSE` or `NOT_CONFIGURED`. Calls made while one is
running share its request.

The `manifest` string goes to native exactly as the server's JSON holds it. It is what the signature
covers, so never parse and re-encode it on the way.

A `rollback` answer is only reported. The app decides whether to call a retreat.

`mandatory` and `install_mode` are passed through on the release: see [Update rules](#update-rules).

## Install codes

| Code                                                           | Meaning                                                    |
| -------------------------------------------------------------- | ---------------------------------------------------------- |
| `STAGED`, `ALREADY_PENDING`, `ALREADY_ACTIVE`                  | success (`ok`)                                             |
| `INSTALL_IN_PROGRESS`                                          | another install is running; this one did nothing           |
| `CANCELLED`                                                    | the signal or a retreat stopped it                         |
| `NOT_CONFIGURED`                                               | OTA is off: settings, another process, or no native module |
| `SIGNATURE_INVALID`, `INVALID_RELEASE`, `INCOMPATIBLE_RUNTIME` | the release is not acceptable                              |
| `STALE_RELEASE`, `ROLLED_BACK_RELEASE`                         | older than one already staged, or rolled back before       |
| `RELEASE_IN_USE`, `ROLLBACK_PENDING`                           | try again after the next launch                            |
| `TOO_LARGE`, `INSUFFICIENT_SPACE`, `STORAGE_ERROR`             | the device cannot take it                                  |
| `NETWORK`, `INSECURE_URL`                                      | the download failed or was refused                         |
| `PACKAGE_MISMATCH`, `PACKAGE_INVALID`                          | the package is not what was signed, or unsafe              |
| `UNKNOWN`                                                      | a code from a newer native half; `detail` has it           |

See [INSTALLER.md](INSTALLER.md) for when each happens. Progress has a phase (`DOWNLOADING`,
`VERIFYING`, `STAGING`); byte counts are set only while downloading, can start above zero and can go
back. Aborting has no effect once the release is being staged.

## Threads and reloads

Installs run off the JavaScript thread. `notifyAppReady`, the retreats and `getCurrentRelease` have
a queue of their own, so a long install does not delay them.

Reloading JavaScript does not cancel an install. The old caller hears nothing more, and the new one
gets `INSTALL_IN_PROGRESS` until it ends.

## Version skew

This JavaScript ships inside OTA bundles, so it can be older or newer than the native half in the
app. Changes to `src/native/NativeRNOta.ts` must only add. Without the native module nothing
crashes: installs answer `NOT_CONFIGURED` and the other calls answer false or null.

## Not in this version

A React hook, restarting the process, rules for metered networks, limits on how often to update,
update rules for the step-by-step `install`, staged rollout, background downloads, the old
architecture and Expo.
