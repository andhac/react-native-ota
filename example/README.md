# Example app

A bare React Native 0.89.1 app that wires `react-native-ota` as
[RUNTIME.md](../packages/client/docs/RUNTIME.md) describes, for trying it on devices.

**Android:** the release build (arm64) has run on a phone with Android 17: it shows v1 and its
picture. **iOS:** the release build (arm64) has run on an iPhone 17 simulator with iOS 26.5, not on
an iPhone. The [manual update tests](MANUAL_TESTS.md) 0 to 6 passed on both, with the local server
below, before instant apply was added and the Android app moved to `RNOta.reactHost`. Since then,
checks 6 to 10 have passed on the iOS simulator. On Android only a first launch has been run: it
shows v1.

Use **release builds**. A debug build never launches a downloaded bundle.

## Set up

From the repository root (Node 22.13 or newer):

```bash
npm ci && npm run build
```

## Build for Android

Needs JDK 17 and the Android SDK (platform 37, build-tools 37, NDK 28.2):

```bash
cd example/android
./gradlew :app:assembleRelease -PreactNativeArchitectures=arm64-v8a
```

Then, from the same folder, on a connected phone:

```bash
adb install -r app/build/outputs/apk/release/app-release.apk
```

Leave out `-PreactNativeArchitectures` to build for every architecture (not tried).

## Build for iOS

Needs Xcode (tried with 26.6) and CocoaPods:

```bash
cd example/ios
LANG=en_US.UTF-8 pod install
```

Then, from the same folder, build for the simulator (no signing):

```bash
xcodebuild -workspace RNOtaExample.xcworkspace -scheme RNOtaExample -configuration Release \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath build/dd \
  ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build
```

The app is `build/dd/Build/Products/Release-iphonesimulator/RNOtaExample.app`. It also builds after
`USE_FRAMEWORKS=static pod install`. A build for an iPhone has not been tried.

## OTA public key

The app builds without a key; OTA is then off and the reason is logged under `RNOta`.
`ota:keys` (below) puts one in place. To use another key instead, put the public key (64 hex digits, comma separated for more than one) in
`example/.dev-keys/public-key.hex`, which git ignores, and rebuild. It can also be passed to one
build: `-PrnotaPublicKeys=…` for Gradle, `RNOTA_PUBLIC_KEYS=…` for `xcodebuild`.

The private half never belongs in this repository. Never use the RFC 8032 test key from
`packages/protocol/fixtures`.

## Publish an update

All from the repository root, after `npm ci && npm run build`:

```bash
npm run ota:keys -w react-native-ota-example
```

That makes the signing key, once: build and install the app after it (above). `-- --force` replaces
the key, and the app then has to be rebuilt. Publish a new version for `android`, `ios` or `all`,
and serve it:

```bash
npm run ota:publish -w react-native-ota-example -- all
```

```bash
npm run ota:serve -w react-native-ota-example
```

The server listens on `127.0.0.1:8787`, which is what the app asks (`src/otaConfig.ts`), and logs
each request. On Android forward the port from the phone to this machine; the iOS simulator needs
nothing, and a physical iPhone would need an HTTPS server.

```bash
adb reverse tcp:8787 tcp:8787
```

In the app press **Check**, then **Install**, close the app completely and open it again. It shows
the new label (v2, v3, …) and that version's striped picture.

Each version is a release build of this app with another label and picture, which
`server/publish.mjs` generates: no tracked file changes. Releases are kept in `releases/`, which
git ignores, per platform and runtime version. Their sequence keeps rising after that folder is
deleted.

Plain HTTP is allowed to `localhost` and `127.0.0.1` only (debug Android builds allow any host, for
Metro).

## Test switches

The server reads what to offer on every request, so it need not be restarted. Each `ota:offer`
replaces the one before it.

| To try                                           | Command, after `npm run … -w react-native-ota-example --`          |
| ------------------------------------------------ | ------------------------------------------------------------------ |
| The newest release (the start)                   | `ota:offer -- latest`                                              |
| No update                                        | `ota:offer -- none`                                                |
| An older release                                 | `ota:offer -- <release id>`                                        |
| A rollback answer                                | `ota:offer -- rollback <release id>`                               |
| A bad signature                                  | `ota:offer -- latest --bad-signature`                              |
| A slow download, to cancel or to stop the server | `ota:offer -- latest --bytes-per-second 20000`                     |
| A release that throws at start                   | `ota:publish -- ios --throws`                                      |
| A release for another runtime version            | `ota:publish -- ios --runtime 2.0.0`, then `ota:offer -- <its id>` |
| A required release                               | `ota:offer -- latest --mandatory`                                  |
| Another install mode                             | `ota:offer -- latest --install-mode IMMEDIATE`                     |
| What there is, and what is offered               | `ota:offer -- list`                                                |

In full, for example:

```bash
npm run ota:offer -w react-native-ota-example -- latest --bytes-per-second 20000
```

## Usage reports

The app has [usage reports](../packages/client/docs/JS_API.md#usage-reports) on, and the server
prints each one it receives on a `report:` line. Remove `reports` from
[`src/otaConfig.ts`](src/otaConfig.ts) to send nothing.

## Signing

The Android release build is signed with the React Native template's **public** debug keystore
(`android/app/debug.keystore`). Never ship an app signed this way.

## Publishing another version

`src/release.ts` holds the label and picture that tell one release from another.
