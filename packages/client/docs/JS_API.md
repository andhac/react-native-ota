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

OtaClient.configure({ serverUrl: 'https://ota.example.com', appId: 'my-app', channel: 'production' });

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

| Method | Answer |
|---|---|
| `configure` | the server, app and channel; needed before `checkForUpdate` and `sync` |
| `checkForUpdate` | `none`, `update` or `rollback` |
| `sync` | what it did, see below |
| `applyUpdate` | true when JavaScript is about to reload into another release |
| `install` | a code; rejects only if the bridge itself fails |
| `notifyAppReady` | false when there is nothing to confirm, as for the app's own bundle, or not yet, as in a background start |
| `rollbackToEmbedded`, `rollbackToPrevious` | whether anything changed; also cancels a running install |
| `getCurrentRelease` | what runs, what waits, runtime and binary version; null when OTA is off |

## sync

`sync` is `notifyAppReady`, `checkForUpdate` and `install` in one call. It takes the `onProgress` and
`signal` of `install`, and `notifyAppReady: false` to leave the running release unconfirmed.

| `status` | Meaning |
|---|---|
| `upToDate` | nothing newer to run |
| `staged` | `releaseId` is verified; with `applying`, about to run, otherwise at the next launch. With `mandatory`, the release is required: see below |
| `rollbackRequested` | the server asks to retreat to `toRelease`; nothing is applied |
| `checkFailed` | `failure` as for `checkForUpdate`; offline is `NETWORK` |
| `installFailed` | `result` is the install result that says why |
| `failed` | the native module itself failed; `detail` is for logs |

It never rejects once `configure` has been called. If confirming fails, the run goes on and the
result has `confirmError`.

A required release (`mandatory`) is downloaded and staged like any other, and `sync` does not reload
for it. The app shows its own "please update" screen and calls `applyUpdate` from there. If that
answers false, ask the user to close and reopen the app.

Calls made while one is running share it: one request and one install, with the options of the call
that started it. Each call that did not pass `notifyAppReady: false` still confirms for itself, so a
caller that opted out cannot keep another's release unconfirmed.

## When a change takes effect

An installed release, and a retreat, apply at the next launch unless the app asks for more.

- **Android:** at the next **process** start when the host is wired with `RNOta.bundleFile`, which
  asks for the bundle once per process. With `RNOta.reactHost` also at any reload of JavaScript.
- **iOS:** at the next start or reload.

A debug build downloads and stages releases but never launches them.

## Applying at once

Nothing reloads unless the app asks: `sync({ applyNow: true })`, or `applyUpdate()` after an
`install` or a retreat. JavaScript loads again in the same process, into the staged release.

- Android needs the host from `RNOta.reactHost` (see [RUNTIME.md](RUNTIME.md)); iOS needs nothing
  beyond the usual `bundleURL`.
- The answer is false, and nothing happens, when there is nothing to apply, the host is not wired
  for it, OTA is off, or in a debug build. The release then waits for the next launch.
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

`mandatory` and `install_mode` are passed through on the release; `checkForUpdate` and `install` do
not act on them. `sync` reports `mandatory`, and does not act on `install_mode`.

## Install codes

| Code | Meaning |
|---|---|
| `STAGED`, `ALREADY_PENDING`, `ALREADY_ACTIVE` | success (`ok`) |
| `INSTALL_IN_PROGRESS` | another install is running; this one did nothing |
| `CANCELLED` | the signal or a retreat stopped it |
| `NOT_CONFIGURED` | OTA is off: settings, another process, or no native module |
| `SIGNATURE_INVALID`, `INVALID_RELEASE`, `INCOMPATIBLE_RUNTIME` | the release is not acceptable |
| `STALE_RELEASE`, `ROLLED_BACK_RELEASE` | older than one already staged, or rolled back before |
| `RELEASE_IN_USE`, `ROLLBACK_PENDING` | try again after the next launch |
| `TOO_LARGE`, `INSUFFICIENT_SPACE`, `STORAGE_ERROR` | the device cannot take it |
| `NETWORK`, `INSECURE_URL` | the download failed or was refused |
| `PACKAGE_MISMATCH`, `PACKAGE_INVALID` | the package is not what was signed, or unsafe |
| `UNKNOWN` | a code from a newer native half; `detail` has it |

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

A React hook, restarting the process, critical sections, install modes, staged rollout,
telemetry, background downloads, the old architecture and Expo.
