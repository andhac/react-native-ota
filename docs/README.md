# react-native-ota — Documentation

Design contracts for implementation. MS0 (monorepo scaffold) is in progress; OTA runtime behavior starts at MS1.

| Document | What it contains |
|---|---|
| [ARCHITECTURE.md](ARCHITECTURE.md) | The approved system design: 14 modules (M1–M14) with purpose/responsibilities/failure cases/testing, resolver–manager split, diagrams, monorepo layout, Postgres schema, REST API spec, build order |
| [ROADMAP.md](ROADMAP.md) | Implementation plan: milestones MS0–MS10, Epic → Feature → Task → Subtask WBS, acceptance criteria, path to npm 1.0 |
| [specs/state-json.md](specs/state-json.md) | Normative `state.json` schema v1 (pointer file for M1/M2) |
| [../packages/client/docs/BUNDLE_STORE.md](../packages/client/docs/BUNDLE_STORE.md) | M2 Bundle Store design: atomic writes, recovery, API |
| [../packages/client/docs/BUNDLE_RESOLVER.md](../packages/client/docs/BUNDLE_RESOLVER.md) | M1 Bundle Resolver: read-only path resolution |
| [../packages/client/docs/BOOT_WATCHDOG.md](../packages/client/docs/BOOT_WATCHDOG.md) | M6 Boot Watchdog: boot.json + rollback signal |
| [../packages/client/docs/ROLLBACK_ENGINE.md](../packages/client/docs/ROLLBACK_ENGINE.md) | Rollback Engine: Store pointer flips after watchdog |
| [../packages/client/docs/BUNDLE_VERIFIER.md](../packages/client/docs/BUNDLE_VERIFIER.md) | M5 Bundle Verifier: SHA-256 + Ed25519, fail-closed validation |
| [../packages/client/docs/INSTALLER.md](../packages/client/docs/INSTALLER.md) | M3 installer: verify, download, unpack and stage one release |
| [../packages/client/docs/RUNTIME.md](../packages/client/docs/RUNTIME.md) | Native configuration, the per-process objects and the launch helpers |
| [internals/android-bundle-loading.md](internals/android-bundle-loading.md) | Verified RN 0.82 Android boot/bundle-loading chain, interception points P1–P7, hard rules |
| [internals/ios-bundle-loading.md](internals/ios-bundle-loading.md) | Verified RN 0.82 iOS boot/bundle-loading chain, interception points I1–I8, cross-platform resolver contract |

Reference sources: RN `0.82-stable` files mirrored under `.rn-src/` (android + ios) — all `file:line` citations in the internals docs point there.

Next phase: **MS5 — Downloader (M4) + Update Manager (M3) + Public API (M9)**.
