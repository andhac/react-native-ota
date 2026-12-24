# Runtime — Design Notes

> The host app's way in: reads the native configuration, owns the one Bundle Store, Watchdog, Boot
> Coordinator and Installer of the process, and answers which bundle to load.\
> There is no TurboModule yet, so **do not wire this into an app you ship**: nothing can call
> `notifyAppReady`, and every downloaded release would be rolled back.

Sources:

- Android: `android/src/main/java/com/rnota/runtime/`, glue in `com/rnota/RNOta.kt`
- iOS: `ios/RNOta/Runtime/`, glue in `ios/RNOta/RNOta.swift`

`RNOta` is the only public native entry point; the store, watchdog, coordinator and installer are
internal, so an app cannot make a second set that would not share their locks.

The glue only gathers what the platform knows: directory, version, build type and settings. The
decisions are in `OtaRuntime` and `OtaSettings`, which the JVM and Swift tests cover.

---

## Host wiring

Not built against React Native yet. The hooks are those of react-native 0.89.1.

Android, `MainApplication`:

```kotlin
getDefaultReactHost(
  context = applicationContext,
  packageList = PackageList(this).packages,
  jsBundleFilePath = RNOta.bundleFile(applicationContext),  // null: the app's own bundle
)
```

iOS, the React Native factory delegate:

```swift
override func bundleURL() -> URL? {
  #if DEBUG
  RCTBundleURLProvider.sharedSettings().jsBundleURL(forBundleRoot: "index")
  #else
  RNOta.bundleURL() ?? Bundle.main.url(forResource: "main", withExtension: "jsbundle")
  #endif
}
```

| | Android | iOS |
|---|---|---|
| Asked | once per process; the answer is kept | at start and at every reload |
| Update or retreat takes effect | next process start | next start or reload |
| OTA directory | `noBackupFilesDir/ota` | `Application Support/ota`, excluded from backup |
| Debug build | debuggable flag | `DEBUG` compile condition |

**Android processes.** OTA runs only in the app's main process (`applicationInfo.processName`, so a
renamed one counts). Every process an app declares with `android:process` runs
`Application.onCreate`, but the coordinator's locks reach only its own process, and a launch there
would count an attempt that nothing confirms. Those processes get the app's own bundle, so their
JavaScript can differ from the main process's. If Android will not give the process name, OTA stays
off: a missed update can be installed later, a good release rolled back cannot.

A debug build always gets null and records nothing. Android falls back to the given bundle when
Metro is down, and a `notifyAppReady` from a Metro bundle must not confirm a downloaded one.

## Settings

Android: `<meta-data>` in `<application>`. iOS: Info.plist. JavaScript cannot set them.

| Android (`com.rnota.`…) | iOS (`RNOta`…) | Value |
|---|---|---|
| `publicKeys` | `PublicKeys` | required; Ed25519 keys, 64 hex digits each, comma separated (iOS also an array) |
| `runtimeVersion` | `RuntimeVersion` | required; a string |
| `maxPackageSizeMiB` | `MaxPackageSizeMiB` | default 200 |
| `maxExtractedSizeMiB` | `MaxExtractedSizeMiB` | default 512 |
| `freeSpaceReserveMiB` | `FreeSpaceReserveMiB` | default 50; 0 allowed |
| `minimumSequence` | `MinimumSequence` | default none |
| `allowInsecureHttp` | `AllowInsecureHttp` | default false |

```xml
<meta-data android:name="com.rnota.publicKeys" android:value="@string/rnota_public_keys" />
<meta-data android:name="com.rnota.runtimeVersion" android:value="@string/rnota_runtime_version" />
```

Use a string resource for those two: the manifest turns a literal such as `1.0` into a number,
which is rejected.

`allowInsecureHttp` permits plain HTTP to any host in a debug build. In a release build it permits
only the device itself (`localhost`, `127.x.x.x`, `::1`), for redirects too. The platform's own
cleartext rules (Android network security config, iOS App Transport Security) still apply.

The binary version is the version name **and build number** (`1.4.0+27`). The store keeps it
together with `runtimeVersion`, as `<bytes of binary version>:<binary version>/<runtimeVersion>`
(`8:1.4.0+27/1.0.0`), and drops every downloaded release when that text changes. A slot is bound to
its runtime version, and internal and CI builds often reuse a build number. A new binary with the
same three values is not detected.

## Failures

A missing or wrong setting, an unknown version, or an error during set-up gives no runtime: the app
loads its own bundle, and the reason is logged under `RNOta`. On Android this covers exceptions and
`LinkageError`; other errors, such as `OutOfMemoryError`, still propagate. One wrong value rejects
the whole configuration.

## Known limits

- **To settle before production:** a background start that creates the React host but never calls
  `notifyAppReady` counts as a failed attempt. Two in a row would roll back a good release.
- The library cannot be linked into an app until the native module exists: `OtaPackage` is still a
  placeholder that is not a `ReactPackage`.
- The Android glue has only been type-checked against `android.jar`; nothing has run on a device or
  emulator. The iOS glue has been compiled for macOS only.
