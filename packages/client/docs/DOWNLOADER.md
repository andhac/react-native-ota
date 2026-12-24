# Downloader (M4) — Design Notes

> The download core only. Background scheduling is not wired yet, and nothing calls it in a
> running app.

Sources:

- Android: `packages/client/android/src/main/java/com/rnota/downloader/`
- iOS: `packages/client/ios/RNOta/Downloader/`

---

## Responsibility

Fetch one package to disk and resume it safely. The bytes are opaque: **a completed download is
not verified.** It never reads or writes `state.json` or `slots/`.

```
<app-data>/ota/downloads/<release-id>/
├── package.zip.part    ← bytes received so far
├── resume              ← expected size, ETag, Last-Modified (one per line)
└── package.zip         ← complete (exact expected size)
```

The id follows the slot-id rules. `downloads/` is on the same volume as `slots/`.

## Contract

`download(request, cancellation, onProgress)` takes `id`, `url` and `expectedSize` (the
manifest's `packageSize`). It blocks, so call it off the main thread, and it never throws. A
completed package of the right size is returned without a request.

The caller (M3) must:

- call `discard(id)` when verification fails, or the same file is returned again;
- call `discard(id)` or `prune(keep)` to remove downloads it no longer wants. Nothing expires them.

`discard` and `prune` leave running downloads alone.

## Resume

A partial is continued with `Range` and `If-Range` only if it was made for the same expected size
and has a strong `ETag` or a `Last-Modified`. Otherwise the download starts again.

| Server answers | Result |
|---|---|
| 206 with the exact missing range and the same validator | append |
| 206 with another range or validator | discard the partial, retry |
| 200 (range ignored, or file changed) | start again from zero |
| 416 | discard the partial, retry |

The URL may differ between calls, because signed URLs expire.

## Rejections and retries

| Condition | Reason | Retried |
|---|---|---|
| `expectedSize` above `maxPackageSize` (default 200 MiB), before any request | `TOO_LARGE` | no |
| Not enough free space before a request (the partial is kept) | `DISK_FULL` | no |
| Declared length above what is missing, or more bytes than expected while streaming | `TOO_LARGE` | no |
| Declared length below what is missing | `SIZE_MISMATCH` | no |
| `text/*`, JSON or XML content type (checked before writing) | `UNEXPECTED_CONTENT_TYPE` | no |
| Connection failure, stall, truncated body | `NETWORK` | yes |
| 408, 429, 500, 502, 503, 504 | `HTTP_STATUS` | yes |
| Other status, more than 5 redirects | `HTTP_STATUS` | no |
| `http://` URL or redirect | `INSECURE_URL` | no |
| Disk full while writing (the partial is removed) | `DISK_FULL` | no |

Retries wait 1 s, doubling to at most 30 s, for 5 attempts per call. The partial survives a failed
or cancelled call, so the next call continues it. There is no jitter, and `Retry-After` is ignored.

HTTPS is required. `allowInsecureHttp` exists for local development and tests.
`insecureHttpLoopbackOnly` narrows it to `localhost`, `127.x.x.x` and `::1`, judged from the URL
text, and refuses a URL with a user name or backslash. Release builds set it ([RUNTIME.md](RUNTIME.md)).

## Size and space limits

Before each request, the bytes still to be written, the request's `reservedBytes` (default 0) and
`freeSpaceReserve` (default 50 MiB) must be free on the volume. If free space cannot be determined, the download goes ahead. The lookup is
`freeSpace` in the config. The installer passes the extracted size as `reservedBytes`, and the
extractor checks space again. Policy (M7) may set stricter limits.

## Platform differences

- **Android:** `cancel()` asks the connection to disconnect on a separate thread. On the JVM used
  by the tests this does not wake a read that is waiting on a silent server, so the call ends at
  the idle timeout (30 s by default). Behaviour on a device has not been checked.
- **iOS:** when a connection fails, `URLSession` can discard bytes it received but had not yet
  delivered. The file stays correct; the resume just starts earlier.
- **iOS:** there is one idle timeout; Android also has a connect timeout.

## Not done

- `WorkManager` worker and background `URLSession` (downloads stop when the app does)
- Wi-Fi-only option
- iOS: a privacy manifest (`PrivacyInfo.xcprivacy`) declaring the disk space API used by the
  free-space check, which App Store review requires
