# react-native-ota (client)

The device-plane npm library: TypeScript SDK + Android (Kotlin) + iOS (Swift) native modules.

## Status

Implemented as standalone native modules: Store, Resolver, Watchdog, Rollback Engine, Bundle Verifier, Archive Extractor, Boot Coordinator, Downloader core, Installer, Runtime (configuration and launch helpers), and the TurboModule with its JavaScript API. The [example app](../../example) builds in release on an Android phone and on the iOS simulator, and on each has installed and started one update from its local server.

Not yet: signing tooling and key embedding, background downloading, `sync()` and the React hook.

## Docs

- [docs/BUNDLE_STORE.md](docs/BUNDLE_STORE.md)
- [docs/BUNDLE_RESOLVER.md](docs/BUNDLE_RESOLVER.md)
- [docs/BOOT_WATCHDOG.md](docs/BOOT_WATCHDOG.md)
- [docs/ROLLBACK_ENGINE.md](docs/ROLLBACK_ENGINE.md)
- [docs/BUNDLE_VERIFIER.md](docs/BUNDLE_VERIFIER.md)
- [docs/BOOT_LIFECYCLE.md](docs/BOOT_LIFECYCLE.md)
- [docs/DOWNLOADER.md](docs/DOWNLOADER.md)
- [docs/ARCHIVE_EXTRACTOR.md](docs/ARCHIVE_EXTRACTOR.md)
- [docs/INSTALLER.md](docs/INSTALLER.md)
- [docs/RUNTIME.md](docs/RUNTIME.md)
- [docs/JS_API.md](docs/JS_API.md)

| Platform | Path |
|---|---|
| Android | `android/src/main/java/com/rnota/` (`store/`, `resolver/`, `watchdog/`, `rollback/`, `verifier/`, `boot/`, `downloader/`, `extractor/`, `installer/`, `runtime/`) |
| iOS | `ios/RNOta/` (`Store/`, `Resolver/`, `Watchdog/`, `Rollback/`, `Verifier/`, `Boot/`, `Downloader/`, `Extractor/`, `Installer/`, `Runtime/`) |
| JVM tests | `store-jvm/` (`gradle test`) |
| Swift tests | `swift test` from this package |
| JavaScript | `src/` (tests in `tests/`, run `npm test` at the repository root) |

## Why this package exists

Host apps depend on **one** package (`react-native-ota`) that answers “which JS bundle do I run?” and orchestrates check → download → verify → stage → apply after boot. Native code ships in the binary; JS may ship inside OTA bundles (version skew is a permanent design constraint).

## Future responsibilities

| Area | Modules | Milestone |
|---|---|---|
| Bundle Resolver | M1 | MS1 Part 2 (Android), MS3 (iOS wiring) |
| Boot Watchdog | M6 | MS2 / MS3 |
| Verifier | M5 | MS4 ✓ |
| Downloader + Manager + Public API | M4, M3, M9 | MS5 |
| Policy + Telemetry | M7, M8 | MS6 |
