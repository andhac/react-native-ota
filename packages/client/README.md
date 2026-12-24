# react-native-ota (client)

The device-plane npm library: TypeScript SDK + Android (Kotlin) + iOS (Swift) native modules.

## Status

Implemented as standalone native modules: Store, Resolver, Watchdog, Rollback Engine, Bundle Verifier, Archive Extractor, Boot Coordinator, Downloader core, Installer and Runtime (configuration and launch helpers).

Not yet: TurboModule, signing tooling and key embedding, background downloading, the JavaScript update manager, JS API.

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

| Platform | Path |
|---|---|
| Android | `android/src/main/java/com/rnota/` (`store/`, `resolver/`, `watchdog/`, `rollback/`, `verifier/`, `boot/`, `downloader/`, `extractor/`, `installer/`, `runtime/`) |
| iOS | `ios/RNOta/` (`Store/`, `Resolver/`, `Watchdog/`, `Rollback/`, `Verifier/`, `Boot/`, `Downloader/`, `Extractor/`, `Installer/`, `Runtime/`) |
| JVM tests | `store-jvm/` (`gradle test`) |
| Swift tests | `swift test` from this package |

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
