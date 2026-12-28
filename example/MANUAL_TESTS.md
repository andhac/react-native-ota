# Manual update tests

The checks that the update loop works in a real release build. Set up and build as in the
[README](README.md) first, run `ota:keys` **before** building, and keep the server running:

```bash
npm run ota:serve -w react-native-ota-example
```

All `npm` commands run from the repository root. Below, only the Android ones are written out: for
iPhone, say `ios` where they say `android`. Labels (`v2`, `v3`, …) and release ids differ from run
to run.

## Commands used throughout

|               | Android phone                                                | iOS simulator                                                      |
| ------------- | ------------------------------------------------------------ | ------------------------------------------------------------------ |
| Fresh install | `adb install app/build/outputs/apk/release/app-release.apk`  | `xcrun simctl install <udid> <path>/RNOtaExample.app`              |
| Close         | `adb shell am force-stop com.rnota.example`                  | `xcrun simctl terminate <udid> com.rnota.example`                  |
| Open          | `adb shell am start -n com.rnota.example/.MainActivity`      | `xcrun simctl launch <udid> com.rnota.example`                     |
| Reload only   | the **Open** command with `--ez rnota_reload true`, app open | `xcrun simctl spawn <udid> notifyutil -p com.rnota.example.reload` |
| Remove        | `adb uninstall com.rnota.example`                            | `xcrun simctl uninstall <udid> com.rnota.example`                  |

The APK path is relative to `example/android`. On a phone, also run this once per connection:

```bash
adb reverse tcp:8787 tcp:8787
```

"Reopen" below means **Close**, then **Open**. **Reload only** is a hook in the example app: a
release build has no other way to reload JavaScript.

Some Samsung phones open a newly installed app by themselves on a hidden screen and stop it again.
Wait about ten seconds after installing.

If the phone has a second user (a work profile or Secure Folder), add `--user 0` to `adb install` and
`adb uninstall`, so that only your own user is touched.

## 0. Fresh install

Remove the app, install it and open it. It shows **v1** and its picture, `running: embedded`.

## 1. Install an update

```bash
npm run ota:publish -w react-native-ota-example -- android
```

**Check**, **Install**: the log shows `DOWNLOADING`, `VERIFYING`, `STAGING`, then `STAGED`, and
`pending` names the release. Reopen: **v2** and its picture, `notifyAppReady: true`.

## 2. A release that throws at start

```bash
npm run ota:publish -w react-native-ota-example -- android --throws
```

**Check**, **Install**. Reopen three times. The first two times the app crashes; the third shows v2
again. **Check**, **Install**: `ROLLED_BACK_RELEASE`.

## 3. Roll back by hand

```bash
npm run ota:publish -w react-native-ota-example -- android
```

**Check**, **Install**, reopen: the new release (v4). **Roll back to previous**, reopen: v2.
**Roll back to embedded**, reopen: v1. **Check**, **Install** (v4 again): `STALE_RELEASE`.

## 4. Failed installs leave the running release alone

First publish, **Check**, **Install** and reopen, so that a downloaded release is running (v5).

**Bad signature** gives `SIGNATURE_INVALID`:

```bash
npm run ota:publish -w react-native-ota-example -- android
```

```bash
npm run ota:offer -w react-native-ota-example -- latest --bad-signature
```

**Another runtime version** gives `INCOMPATIBLE_RUNTIME`. Offer it by the id that `publish` prints:

```bash
npm run ota:publish -w react-native-ota-example -- android --runtime 2.0.0 --label v9
```

```bash
npm run ota:offer -w react-native-ota-example -- <that id>
```

**Server stopped mid-download** gives `NETWORK`:

```bash
npm run ota:offer -w react-native-ota-example -- latest --bytes-per-second 20000
```

**Check**, **Install**, and stop the server (Ctrl-C) only once the screen counts downloaded bytes.
The app retries, then gives up. Start the server and press **Install** again: `STAGED`, and the
server logs `range=bytes=<n>-` with `-> 206`. A line with `range=-` means nothing was resumed.

**Cancel** gives `CANCELLED`. Reopen, publish again, **Check**, **Install**, then **Cancel** within
a few seconds. **Install** again: `STAGED`, with `-> 206` in the server log.

Return to full speed, then reopen so that the new release is running:

```bash
npm run ota:offer -w react-native-ota-example -- latest
```

## 5. A new app build drops the downloaded release

Raise the build number, install over the app (do not remove it first) and open it. It shows **v1**,
`running: embedded`, and the new number after `+` in `binary`.

Android: change `versionCode 1` to `2` in `android/app/build.gradle`, build, run
`adb install -r app/build/outputs/apk/release/app-release.apk`, and undo the change.

iOS: add `CURRENT_PROJECT_VERSION=2` to the `xcodebuild` command in the README, then
`xcrun simctl install` the result over the app. No file changes.

## 6. Reload after an install

**Check**, **Install**, then **Reload only**. The new release shows at once, in the same process.

The example app wires Android with `RNOta.reactHost`. An app wired with `RNOta.bundleFile` instead
keeps the old bundle on Android until its process restarts.

## 7. `sync()`

```bash
npm run ota:publish -w react-native-ota-example -- android
```

- **Sync**: `staged`, with `"applying":false`, and `pending` names the release. Reopen: it runs.
- Stop the server, **Sync**: `checkFailed`, `NETWORK`, and no error on screen. Start the server.
- Publish again, **Sync twice**: two lines with the same result. The server logs one check and one
  download.

## 8. Apply without restarting

"At once" means the same process, with no reopening.

- Publish, **Sync and apply**: the new release shows at once, with `notifyAppReady: true`.
- With a release still `pending`, **Apply now** does the same.
- **Roll back to embedded**, **Apply now**: **v1** at once.
- Publish with `--throws`, **Sync and apply**: the app crashes. Reopen: it crashes again. Reopen: the
  release from before. **Sync**: `installFailed`, `ROLLED_BACK_RELEASE`.

## 9. Background starts

A start nobody sees must not count against a release. The library logs each one as `background start`
under `RNOta`; an ordinary launch must log none.

**iOS simulator.** This needs a signed build: in the README's `xcodebuild` command, replace
`CODE_SIGNING_ALLOWED=NO` with `CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-` (no account or
certificate needed). The app then starts a background download when told to; ending the process
during it makes iOS start the app again, unseen.

1. Publish, **Sync**: the release is `pending`.
2. Slow the server, and give the app something to download (any release package):

   ```bash
   npm run ota:offer -w react-native-ota-example -- latest --bytes-per-second 20000
   ```

   ```bash
   echo "http://127.0.0.1:8787/v1/packages/ios/<id>/package.zip" > "$(xcrun simctl get_app_container <udid> com.rnota.example data)/Documents/background-url"
   ```

3. With the app open, start the download:

   ```bash
   xcrun simctl spawn <udid> notifyutil -p com.rnota.example.download
   ```

4. When the server logs the request, find the app's process and end it with `kill -9 <pid>`:

   ```bash
   xcrun simctl spawn <udid> launchctl list | grep com.rnota.example
   ```

5. About half a minute later the app runs again. The log shows `background start (state 2, role 6)`.
   Tap the icon: the new release, confirmed. Return the server to full speed.

With `--throws` at step 1, the app crashes unseen at step 5. Then open it three times: the first two
crash, the third shows the release from before.

**Android phone** (run on a Samsung, Android 17). A plain background start, as a push message makes one:

1. Publish, **Sync**: the release is `pending`. Close the app.
2. Start it with nothing on screen, three times, closing it after each:

   ```bash
   adb shell am broadcast --include-stopped-packages -n com.rnota.example/.BackgroundStartReceiver
   ```

3. Open the app: the new release, confirmed. Had those starts counted, it would be gone.

The log shows `background start (importance …)` for each, and an ordinary launch logs none. Then the
same with a foreground service (importance 125), closing the app within ten seconds, before Android
ends it for never showing its notification:

```bash
adb shell am start-foreground-service -n com.rnota.example/.BackgroundStartService
```

**Real iPhone** (not run; required before shipping). Open the app from its icon, several times, also
right after a restart of the phone. The log must never show `background start`.

## 10. Update rules

Each step starts from a release that is running and confirmed. "Offer" means `ota:offer -- latest`
with the flags given, after publishing.

- Offer `--install-mode IMMEDIATE`, **Sync**: `applying: true`, and the new release shows at once.
- Offer `--install-mode IMMEDIATE`, **Start critical section**, **Sync**: `applying: false`, nothing
  changes. **End critical section**: the new release shows.
- Offer `--install-mode IMMEDIATE --mandatory`, **Sync**: `mandatory: true`, nothing changes. **Sync**
  again: the same. **Apply now**: the new release.
- Offer `--install-mode ON_NEXT_RESUME`, **Sync**: nothing changes. Leave the app for a few seconds
  and come back: still nothing. Leave it for more than 5 minutes and come back: the new release.
- Offer `--mandatory` with a release built with `--runtime 2.0.0` (by its id): `installFailed`, no
  `mandatory`.

## 11. Usage reports

The server prints each report on a `report:` line. Start from a fresh install.

- Publish, **Sync**: `offered`, `download_started`, `downloaded` and `staged` arrive. The body has no
  address, path or free text.
- Reopen: `installed` and `confirmed` for that release.
- Publish with `--throws`, **Sync**, then reopen three times: `rolled_back` arrives from the release
  that runs again.
- Publish, **Sync**, **Roll back to previous**, reopen: no `rolled_back`.

- Reports off by configuration: remove `reports` from `src/otaConfig.ts`, build, **Sync**: no
  `report:` line, also after reopening.
- Reports off in the build: put `reports` back and set `com.rnota.disableReports` (Android manifest)
  or `RNOtaDisableReports` (Info.plist) to true, build over the app that had reports on. **Sync** and
  reopen: the update is applied as usual, no `report:` line arrives, and `reports.json` is gone.

## Looking at logs

Android:

```bash
adb logcat -s RNOta ReactNativeJS
```

iOS:

```bash
xcrun simctl spawn <udid> log show --last 5m --predicate 'eventMessage CONTAINS "RNOta" OR eventMessage CONTAINS "throws on purpose"'
```
