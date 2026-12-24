# Example app

A bare React Native 0.89.1 app that wires `react-native-ota` as
[RUNTIME.md](../packages/client/docs/RUNTIME.md) describes, for trying it on devices.

**Android:** the release build (arm64) has run on a phone with Android 17: it shows v1 and its
picture. **iOS:** the release build (arm64) has run on an iPhone 17 simulator with iOS 26.5, not on
an iPhone. No update has been tried, as there is no server yet.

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

Put the public key (64 hex digits, comma separated for more than one) in
`example/.dev-keys/public-key.hex`, which git ignores, and rebuild. It can also be passed to one
build: `-PrnotaPublicKeys=…` for Gradle, `RNOTA_PUBLIC_KEYS=…` for `xcodebuild`.

The private half never belongs in this repository. Never use the RFC 8032 test key from
`packages/protocol/fixtures`.

## Server address

The app asks `http://127.0.0.1:8787` (`src/otaConfig.ts`). The server is not written yet.

Plain HTTP is allowed to `localhost` and `127.0.0.1` only (debug Android builds allow any host, for
Metro). On Android forward the port from the device to this machine:

```bash
adb reverse tcp:8787 tcp:8787
```

The iOS simulator reaches this machine directly. A physical iPhone needs an HTTPS server.

## Signing

The Android release build is signed with the React Native template's **public** debug keystore
(`android/app/debug.keystore`). Never ship an app signed this way.

## Publishing another version

`src/release.ts` holds the label and picture that tell one release from another.
