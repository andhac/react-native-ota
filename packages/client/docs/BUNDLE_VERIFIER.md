# Bundle Verifier (M5)

The **Bundle Verifier** is the security gate for OTA packages. It answers a single question:

> Is this bundle valid according to the configured verification policy?

It **never** activates a bundle, mutates `state.json`, downloads content, or talks to React Native. Another module (Update Manager, M3) decides what to do with the result.

---

## 1. Responsibility

| Owns | Does not own |
|------|----------------|
| Integrity checks (SHA-256) | Slot lifecycle / `state.json` |
| Authenticity checks (Ed25519 manifest signature) | Download / quarantine extraction |
| Path-safety for verification targets | Rollback / boot watchdog |
| Structured `VerificationResult` | Update policy / telemetry |
| Optional `runtimeVersion` constraint check | Bundle activation (`setActiveSlot`, etc.) |

**Platform locations**

- Android: `packages/client/android/src/main/java/com/rnota/verifier/`
- iOS: `packages/client/ios/RNOta/Verifier/`

---

## 2. Verification pipeline

Deterministic sequence — fail closed on the first failed check:

```
Bundle / slot
  ↓
allowedRoot provided?             → (required at API level)
  ↓
Path under allowedRoot?           → PATH_UNSAFE (symlinks resolved first)
  ↓
Exists, regular file, readable?   → BUNDLE_MISSING / BUNDLE_UNREADABLE
  ↓
Non-empty?                        → BUNDLE_EMPTY
  ↓
Expected size (if provided)?      → SIZE_MISMATCH
  ↓
Manifest parse + bundle.file      → MANIFEST_* / BUNDLE_FILENAME_MISMATCH
  ↓
Ed25519 over canonical JSON       → SIGNATURE_*
  ↓
runtimeVersion (if running set)?  → RUNTIME_MISMATCH
  ↓
Signed bundle size                → SIZE_MISMATCH
  ↓
SHA-256 hash                      → HASH_MISMATCH / MALFORMED_HASH
  ↓
Asset hashes (slot mode)          → HASH_MISMATCH / PATH_UNSAFE
  ↓
VERIFIED
```

### APIs

**Single file** — `verify(VerificationRequest)`:

- Validates one file (typically `bundle.hbc`) against an expected SHA-256 hex digest.
- **`allowedRoot` is required** — there is no opt-out path validation mode.
- Optional signed manifest. Supplying **any** of manifest file, detached signature or public keys
  requires all of them: a missing piece is `MANIFEST_MISSING` or `SIGNATURE_MISSING`.

**Slot directory** — `verifySlot(...)`:

- Reads `manifest.json` and `manifest.json.sig` (Base64 detached Ed25519 signature).
- **`allowedRoot` is required** — slot directory must resolve under it.
- Verifies signature against a **list** of trusted 32-byte raw public keys (key rotation).
- Enforces `manifest.bundle.file == "bundle.hbc"` (store invariant).
- Verifies `bundle.hbc` and every listed asset hash against the signed manifest.

---

## 3. Path trust boundary

- `allowedRoot` is **mandatory** on both `verify()` and `verifySlot()`.
- Targets are resolved with `canonicalFile` / `resolvingSymlinksInPath()`, checked against the
  resolved root, and then **the resolved path is the one opened** (regular files only, and not a
  symlink: iOS opens with `O_NOFOLLOW`, Android checks just before opening).
- In `verifySlot()`, the manifest, signature, bundle and assets must resolve inside the **slot**,
  not merely inside `allowedRoot`. A symlink that stays inside the slot is allowed.
- A missing or out-of-root path never falls through to hash/signature checks.

### Asset paths

A manifest asset path must be a canonical `/`-separated relative path in one of these places,
otherwise `PATH_UNSAFE`:

| Allowed | Depth | Written by Metro for |
|---|---|---|
| `assets/…` | any | iOS |
| `raw/<file>` | exactly one level | Android files that are not drawables, and `raw/keep.xml` |
| `drawable-<density>/<file>` | exactly one level | Android images |

`<density>` is `ldpi`, `mdpi`, `hdpi`, `xhdpi`, `xxhdpi`, `xxxhdpi`, or for any other scale a
number without a leading zero followed by `dpi`. Folder names are matched exactly, including case.
There is no bare `drawable/` and no other qualifier.

The Android list is taken from react-native 0.89.1 and its packages: `getAndroidResourceFolderName`
and `getAndroidAssetSuffix` in `@react-native/asset-utils` (`src/AndroidPathUtils.js`), and
`getAssetDestPathAndroid`, `saveAssets` and `createKeepFileAsync` in
`@react-native/community-cli-plugin`. A bundle loaded from a file looks for its images in these
folders beside it (`AssetSourceResolver.drawableFolderInBundle`). Metro writes no other asset
folder for Android. Check this again when raising the React Native version.

**XML drawables do not work in an OTA bundle.** Vector drawables load only through Android's
resource system, and a bundle loaded from a file turns every image into a file path, which the
image library cannot decode (`ImageLoaderModule.resolveResourceSize` in react-native 0.89.1). The
verifier accepts such a file; it will not display. Ship it in the app binary or use a bitmap. This
comes from reading the source and has not been run on a device.

Rejected in every place: empty paths, `.` or `..` segments, empty segments (so leading, trailing
and doubled slashes), backslashes and NUL. Names that merely contain two dots (`image..old.png`)
are valid.

No two assets may have names that differ only in case or Unicode form, and no asset may be both a
file and a directory of another; either is `MANIFEST_INVALID`.

### Residual limitations (time of check / time of use)

Verification reads files by path. A process that can write inside the slot **while or after** it is
verified can swap a parent directory between the check and the open, or replace a file after it
passed. The symlink check only covers the last path component, and hard links are not detected.

On Android the check and the open are two steps, because `java.nio.file` and its
`NOFOLLOW_LINKS` need API 26. Such a process could also put a link in the last component between
the two, which iOS's `O_NOFOLLOW` rules out. Android 7 and some Android 8 releases cache canonical
paths for 30 seconds, so `SafeFiles.canonicalFile` empties that cache before every resolution.

The store lives in app-private storage, so such a process already runs with the app's
privileges; the verifier does not defend against it. Callers must not write to a slot after verifying it.

---

## Manifest fields

The signature covers the whole manifest, including fields this version does not know.
`schemaVersion` is `1`. A manifest without every required field is `MANIFEST_INVALID`, so
manifests in the earlier format, without `releaseId`, `sequence`, `package` or sizes, are rejected.

| Field | Required | Value |
|-------|----------|-------|
| `schemaVersion` | yes | the number `1` |
| `releaseId` | yes | `[A-Za-z0-9][A-Za-z0-9._-]{0,63}`; also the slot name |
| `sequence` | yes | publishing order, higher is newer |
| `runtimeVersion` | yes | non-empty string |
| `package.size`, `package.sha256` | yes | the whole download |
| `bundle.file`, `bundle.sha256`, `bundle.size` | yes | `bundle.file` is `bundle.hbc` |
| `assets[]` with `path`, `sha256`, `size` | no | see Asset paths |

`sequence` and every size are integers from 1 to 2^53 − 1, written without a sign, fraction or
leading zero, so Kotlin, Swift and JavaScript read the same value. The sizes of the bundle and
assets together must not exceed that either. A manifest is at most 4 MiB.

The verifier does not yet compare `sequence` with what was installed before; that belongs to the
installer.

### Before downloading

`verifyManifest(manifestBytes, signatureBase64, trustedPublicKeys, expectedReleaseId,
runtimeVersion)` checks structure, signature, `releaseId` (`RELEASE_MISMATCH`) and
`runtimeVersion`, in that order, without touching disk. Nothing should be downloaded or unpacked
unless it succeeds.

---

## 4. Bundle filename invariant

Committed OTA slots always use `bundle.hbc` ([BUNDLE_STORE.md](./BUNDLE_STORE.md)).

| `manifest.bundle.file` | Result |
|------------------------|--------|
| `"bundle.hbc"` | Accepted (if other checks pass) |
| Any other value | `BUNDLE_FILENAME_MISMATCH` |
| Missing | `MANIFEST_INVALID` |
| `../bundle.hbc` or any other path | `BUNDLE_FILENAME_MISMATCH` |

The verifier always hashes `slots/<id>/bundle.hbc` — never a manifest-redirected path.

---

## 5. Signature payload — canonical JSON

Per **ROADMAP MS4** and **ARCHITECTURE.md M14**, Ed25519 detached signatures are over **canonical JSON bytes**, not raw `manifest.json` file bytes.

Both Android and iOS:

1. Parse the manifest JSON into a typed tree.
2. Re-encode with identical canonical rules.
3. Verify the Ed25519 signature over those bytes.

### Accepted input

Both parsers (`StrictJson.kt`, `StrictJson.swift`) accept the same
documents. Anything else is `MANIFEST_INVALID`.

| Rule | Detail |
|------|--------|
| Encoding | Valid UTF-8. A byte-order mark is rejected |
| Root | A single object, no trailing content |
| Grammar | RFC 8259: no trailing commas, comments or single quotes |
| Whitespace | Only space, tab, LF, CR |
| Duplicate keys | Rejected at every depth, compared after unescaping |
| Numbers | `-? (0 \| [1-9][0-9]*) (. [0-9]+)?` with ASCII digits. **Exponent notation is forbidden** |
| Strings | All RFC 8259 escapes. Unescaped U+0000..U+001F and unpaired surrogates are rejected |
| Depth | At most 64 nested objects / arrays, counting the root |

### Canonicalization rules (v1)

| Rule | Detail |
|------|--------|
| Encoding | UTF-8, no BOM |
| Objects | Keys sorted by **Unicode code point** (equivalently UTF-8 byte order) |
| Arrays | Element order preserved |
| Whitespace | None (compact) |
| Strings | `\"`, `\\`, `\b`, `\f`, `\n`, `\r`, `\t`; other U+0000..U+001F as `\u00xx` (lowercase hex); everything else literal, including `/`, DEL and U+2028 |
| Unicode | **No normalization.** Precomposed and decomposed forms are different strings |
| Numbers | The token exactly as written (`1.0` stays `1.0`, `-0` stays `-0`) |
| Booleans / null | `true`, `false`, `null` |

This is **not** RFC 8785 (JCS): JCS sorts keys by UTF-16 code unit and reformats numbers. A
publisher (M14 CLI) must therefore not use a plain `Array.prototype.sort()` on keys, and must not
round-trip numbers through `Number`.

Golden vectors in `packages/protocol/fixtures/canonical-json/` (valid input with expected bytes,
and inputs that must be rejected) and a signed slot in `packages/protocol/fixtures/signed-slot/`
are run by both the Android and the Swift tests. Publisher tooling must run them too.
The slot is signed with a published RFC 8032 test key, which no app may trust. After editing its
manifest, run `node packages/protocol/fixtures/sign-slot.mjs`.

On-disk `manifest.json` may be pretty-printed; verification uses the canonical payload only.

---

## 6. Supported algorithms

| Check | Algorithm | Notes |
|-------|-----------|-------|
| Bundle / asset integrity | **SHA-256** | Streaming reads; hex compared case-insensitively |
| Manifest authenticity | **Ed25519** detached signature | **BouncyCastle** `Ed25519Signer` (Android/JVM), **CryptoKit** (iOS) |
| Hash encoding | Hex, 64 characters | Case-insensitive; no surrounding whitespace in the manifest |
| Signature encoding | Padded base64, 88 characters | Surrounding space / tab / CR / LF ignored |

Shared constants and hex normalization live in `packages/crypto/src/index.ts` for CLI parity (M14).

---

## 7. Failure behavior

All expected failures return `VerificationResult` with `status = REJECTED` and a typed `VerificationFailureReason`. The verifier **does not throw** for:

- Missing / unreadable files
- Hash or signature mismatch
- Malformed metadata
- Path traversal attempts
- Wrong `bundle.file`

Reason codes align with ARCHITECTURE.md M5:

| Reason | Architecture code |
|--------|-------------------|
| `SIGNATURE_INVALID` | `E_SIG` |
| `HASH_MISMATCH` | `E_HASH` |
| `RUNTIME_MISMATCH` | `E_RUNTIME_MISMATCH` |
| `PATH_UNSAFE` / `BUNDLE_FILENAME_MISMATCH` | `E_ZIP_UNSAFE` (path analogue) |

---

## 8. Security model

- **Fail closed** — missing root, missing hash, missing signature (when keys configured), or any mismatch → rejected.
- **Never trust filenames** — only `bundle.hbc` plus signed manifest hashes.
- **Never trust server responses alone** — verification uses on-disk bytes only.
- **No secrets in logs** — results expose hex digests for diagnostics, not private keys.
- **Constant-time hash comparison** — expected vs actual SHA-256 compared without early exit.

---

## 9. Performance considerations

| Resource | Complexity |
|----------|------------|
| Time | **O(n)** in bundle bytes (single pass streaming hash) |
| Memory | **O(chunk size)** — default 64 KiB read buffer |

---

## Ed25519 on Android

The platform `java.security` has no Ed25519 before
[API 33](https://developer.android.com/reference/java/security/Signature), so `Ed25519Verifier.kt`
uses BouncyCastle's lightweight `Ed25519Signer` on every API level. It registers no JCA provider,
so the host app's security providers are unaffected. iOS uses CryptoKit. Both run the RFC 8032
vectors in `packages/protocol/fixtures/ed25519`.

The dependency is `org.bouncycastle:bcprov-jdk15to18:1.87` (MIT-style licence).

- **Why `jdk15to18`:** `bcprov-jdk18on:1.87` carries multi-release classes that Jetifier in AGP 8.7
  cannot read (`Unsupported class file major version 67`), which breaks host builds that have
  `android.enableJetifier=true`.
- **Duplicate classes:** an app that already gets `bcprov-jdk18on` or another BouncyCastle build
  from a different library will fail with `Duplicate class org.bouncycastle...`. It has to exclude
  one of the two, or substitute one for the other, in its Gradle configuration.
- **Size:** the whole library is about 5.7 MB of dex without R8. With R8, the verifier and what it
  needs (including the Kotlin standard library) came to about 50 KB. No consumer keep rules are
  needed.
- **Crafted signatures:** BouncyCastle verifies with the cofactored equation. CryptoKit does not
  document which it uses, so the two are not guaranteed to agree on a signature deliberately built
  from small-order points. Making one needs control of the signing key. Signatures from a standard
  signer verify on both.

## Android versions

The library supports `minSdk 24`. The JVM tests run on a desktop Java, which has far more than
Android 7, so `store-jvm` also runs [Animal Sniffer](https://www.mojohaus.org/animal-sniffer/)
against the [API 24 signature](https://github.com/open-toast/gummy-bears): `test` fails on any
call from the Android main sources that API 24 does not have. Core library desugaring is not
assumed.

The check does not cover how a platform method behaves, or code inside dependencies. Nothing here
has been run on an Android 7 device or emulator.

---

## 10. What the verifier does NOT do

- Activate, stage, or rollback bundles
- Mutate `state.json`, `boot.json`, or slot directories
- Download manifests or packages
- Extract zip archives (ZipGuard — Downloader / future)
- Replay / freshness checks (`validUntil`, monotonic release ids)
- Telemetry or update policy

---

## 11. Example verification flow

```kotlin
val result = BundleVerifier().verifySlot(
  slotDirectory = File(otaRoot, "slots/release-42"),
  trustedPublicKeys = listOf(rawEd25519PublicKey32Bytes),
  allowedRoot = otaRoot,
  runningRuntimeVersion = BuildConfig.RUNTIME_VERSION,
)
when (result.reason) {
  VerificationFailureReason.NONE -> { /* all checks passed */ }
  VerificationFailureReason.SIGNATURE_INVALID -> { /* E_SIG */ }
  VerificationFailureReason.BUNDLE_FILENAME_MISMATCH -> { /* manifest tried to redirect bundle path */ }
  else -> { /* typed rejection */ }
}
```

---

## 12. Deferred features

| Feature | Target |
|---------|--------|
| M14 CLI `sign` / `verify` implementation | MS8 |
| Safe zip extraction (ZipGuard) | Downloader |
| Binary-version range checks | Policy + manifest schema |
| Replay protection | Update Manager + Policy |
| Build-time public key embedding hooks | Host integration |
| Signed-package fixtures checked by the JS crypto package | M14 |

---

## Manifest v1 (verification subset)

| Field | Rule |
|-------|------|
| `schemaVersion` | Required. Must be the number `1` (`"1"`, `1.0` and `2` are rejected) |
| `runtimeVersion` | String if present. Required to match when the caller supplies the running version |
| `bundle.file` | Required, exactly `"bundle.hbc"` |
| `bundle.sha256` | Required, 64 hex characters |
| `assets` | Optional array (or `null`) of `{ "path", "sha256" }` |

```json
{
  "schemaVersion": 1,
  "runtimeVersion": "0.82.1-hermes",
  "bundle": { "file": "bundle.hbc", "sha256": "<64-hex>" },
  "assets": [
    { "path": "assets/icon.png", "sha256": "<64-hex>" }
  ]
}
```

Detached signature: `manifest.json.sig` — Base64-encoded 64-byte Ed25519 signature over **canonical JSON** bytes.

---

## Related documents

- [ARCHITECTURE.md](../../docs/ARCHITECTURE.md) — M5 module definition
- [BUNDLE_STORE.md](./BUNDLE_STORE.md) — slot layout (`bundle.hbc`, `manifest.json`)
- [ROLLBACK_ENGINE.md](./ROLLBACK_ENGINE.md) — separate concern; verifier never triggers rollback
