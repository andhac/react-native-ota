# Runtime — Design Notes

> The host app's way in: reads the native configuration, owns the one Bundle Store, Watchdog, Boot
> Coordinator and Installer of the process, and answers which bundle to load.\
> JavaScript reaches it through the `RNOta` TurboModule (see [JS_API.md](JS_API.md)).
> **Only partly tried** (see Known limits): updates and rollbacks have run on one Android phone and
> on the iOS simulator, nothing on an iPhone or on Android below 17, so do not ship it before those
> checks.

Sources:

- Android: `android/src/main/java/com/rnota/runtime/`, glue in `com/rnota/RNOta.kt`,
  `RNOtaModule.kt` and `OtaPackage.kt`
- iOS: `ios/RNOta/Runtime/`, glue in `ios/RNOta/RNOta.swift`, `ios/RNOta/RNOtaBridgeFacade.swift`
  and `ios/Module/RNOtaModule.mm`

`RNOta` is the only public native entry point; the store, watchdog, coordinator and installer are
internal, so an app cannot make a second set that would not share their locks.

The glue only gathers what the platform knows and converts values. The decisions are in
`OtaRuntime`, `OtaSettings` and `OtaBridge`, which the JVM and Swift tests cover. The host's launch
code and the module share one runtime.

---

## Host wiring

Autolinking adds the module; the app wires the bundle itself. The hooks are those of react-native
0.89.1.

Android, `MainApplication`:

```kotlin
getDefaultReactHost(
  context = applicationContext,
  packageList = PackageList(this).packages,
  jsBundleFilePath = RNOta.bundleFile(applicationContext),  // null: the app's own bundle
)
```

Or, to apply a release without restarting the app (`applyUpdate` in [JS_API.md](JS_API.md)), use
this host **instead**, without `bundleFile`:

```kotlin
override val reactHost: ReactHost by lazy {
  RNOta.reactHost(applicationContext, PackageList(this).packages)
}
```

It builds the host as `getDefaultReactHost` does, with a bundle loader that asks again each time
JavaScript loads, so every reload is a new launch. It uses React Native APIs marked
`@UnstableReactNativeAPI`, all in `OtaReactHost.kt`, checked with 0.89.1 only. Options of
`getDefaultReactHost` other than the main module path are not offered.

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

|                                | Android                                                              | iOS                                             |
| ------------------------------ | -------------------------------------------------------------------- | ----------------------------------------------- |
| Asked                          | with `bundleFile`, once per process; with `reactHost`, at every load | at start and at every reload                    |
| Update or retreat takes effect | next process start; with `reactHost`, also at a reload               | next start or reload                            |
| OTA directory                  | `noBackupFilesDir/ota`                                               | `Application Support/ota`, excluded from backup |
| Debug build                    | debuggable flag                                                      | `DEBUG` compile condition                       |

**Android processes.** OTA runs only in the app's main process (`applicationInfo.processName`, so a
renamed one counts). Every process an app declares with `android:process` runs
`Application.onCreate`, but the coordinator's locks reach only its own process, and a launch there
would count an attempt that nothing confirms. Those processes get the app's own bundle, so their
JavaScript can differ from the main process's. If Android will not give the process name, OTA stays
off: a missed update can be installed later, a good release rolled back cannot.

A debug build always gets null and records nothing. Android falls back to the given bundle when
Metro is down, and a `notifyAppReady` from a Metro bundle must not confirm a downloaded one.

## Background starts

A start nobody can see opens no boot attempt, so that it cannot roll back a good release
([BOOT_LIFECYCLE.md](BOOT_LIFECYCLE.md#background-starts)). A start is taken for one only when both
of these hold as written; anything else, and any doubt, is counted.

|         | A background start                                                                                                                                   | Counted from               |
| ------- | ---------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------- |
| Android | no started activity, and `ActivityManager.getMyMemoryState` reports `FOREGROUND_SERVICE` (125), or from `SERVICE` (300) up to, not including, `GONE` | the first started activity |
| iOS     | `applicationState` is `.background` **and** the process role is `TASK_NONUI_APPLICATION`, asked on the main thread                                   | `didBecomeActive`          |

Each one is logged under `RNOta` as `background start`, with what the platform reported.

`applicationState` is not enough on iOS: an app with scenes reads `.background` on every normal
launch until it is active, which is after React Native has asked for the bundle. The role comes from
`task_policy_get`. **Apple does not promise what a role means, and this has been seen on the iOS
26.5 simulator only:** a normal launch reported the foreground role (1), a relaunch for a finished
background download role 6. Before shipping, a real iPhone must show that a tap launch does not
report role 6 ([manual test 9](../../../example/MANUAL_TESTS.md)). A background start that reports
anything else is counted, as every start was before.

App prewarming needs nothing: Apple says it suspends the process before any app code runs.

## Settings

Android: `<meta-data>` in `<application>`. iOS: Info.plist. JavaScript cannot set them.

| Android (`com.rnota.`…) | iOS (`RNOta`…)        | Value                                                                           |
| ----------------------- | --------------------- | ------------------------------------------------------------------------------- |
| `publicKeys`            | `PublicKeys`          | required; Ed25519 keys, 64 hex digits each, comma separated (iOS also an array) |
| `runtimeVersion`        | `RuntimeVersion`      | required; a string                                                              |
| `maxPackageSizeMiB`     | `MaxPackageSizeMiB`   | default 200                                                                     |
| `maxExtractedSizeMiB`   | `MaxExtractedSizeMiB` | default 512                                                                     |
| `freeSpaceReserveMiB`   | `FreeSpaceReserveMiB` | default 50; 0 allowed                                                           |
| `minimumSequence`       | `MinimumSequence`     | default none                                                                    |
| `allowInsecureHttp`     | `AllowInsecureHttp`   | default false                                                                   |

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

- **Background starts:** the iOS detection has been run on the simulator only. Some starts that
  nobody sees are still counted: on Android, one with no activity and an importance from 126 to 299,
  as a process that the system or another app holds may report; a Samsung phone opening a freshly
  installed app on a hidden screen for a moment, which looks like a normal start (seen only after a
  fresh install, when nothing is downloaded yet); and closing the app twice before it says ready.
  Every start opens a new trial, for a confirmed release too, so two counted starts that never say
  ready roll it back. A release that fails only in background starts is not rolled back by them.
- The [manual update tests](../../../example/MANUAL_TESTS.md) passed in release builds on an Android
  phone and on the iOS simulator: install and start; a release that throws was rolled back on the
  third launch and then refused; rollback to the previous release and to the embedded bundle; a bad
  signature, another runtime version, a stopped server and a cancel each left the running release
  alone, and the two interrupted downloads resumed; a new build number ran the embedded bundle; a
  reload kept the old bundle on Android and applied the new one on iOS.
  - Android: the [example app](../../../example) builds in release (React Native 0.89.1, Android
    Gradle plugin 9.2.1, arm64) and starts on one phone with Android 17. Without a key OTA is off and
    says why; with one, `getCurrentRelease` and `notifyAppReady` answer, also with minification on.
    Not tried: a debug build, Android below 17, an app outside this repository.
  - iOS: the example app builds in release (React Native 0.89.1 with its prebuilt binaries, Xcode
    26.6, arm64), also with static frameworks, and starts on an iPhone 17 simulator with iOS 26.5.
    Without a key OTA is off and says why; with one, the module answers and the OTA directory is made
    and excluded from backup. Not tried: a debug build, an iPhone, iOS below 26.5, dynamic
    frameworks, an app outside this repository.
