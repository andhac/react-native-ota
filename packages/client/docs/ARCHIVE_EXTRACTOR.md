# Archive extractor (M5)

Unpacks a downloaded package into a new directory: exactly the files the signed manifest lists,
or nothing. `ArchiveExtractor.kt` and `ArchiveExtractor.swift` apply the same checks in the same
order, and both run the corpus in `packages/protocol/fixtures/zip`.

```
extract(archive, manifest, destination) -> ExtractionResult
```

It does not check signatures or hashes. Before calling it, verify the manifest
(`verifyManifest`) and check the whole file against `package.size` and `package.sha256`. After it,
write `manifest.json` and its signature and run `verifySlot`.

## Package format

A zip with one entry per file: `bundle.hbc` and each asset path from the manifest, as UTF-8.
It holds no `manifest.json` and no directory entries.

No file may be empty. The manifest requires every size to be positive, so a release with a
zero-byte asset is rejected as `MANIFEST_INVALID`. The publishing tool has to refuse an empty
file and name it.

| Allowed                           | Rejected                                         |
| --------------------------------- | ------------------------------------------------ |
| stored or deflate                 | other methods, encryption, zip64, multiple disks |
| sizes and CRC in the local header | data descriptors                                 |
| regular files (or no Unix mode)   | symlinks, directories, devices                   |
| extra fields                      | entry and archive comments                       |

The entries must fill the file from its first byte to the central directory with no gap or
overlap, and each local header must agree with the directory. Nothing can sit in the archive that
this reader does not see.

A tool that writes data descriptors (flag bit 3) produces packages that are rejected, as
`java.util.zip.ZipOutputStream` does for deflated entries. The publishing tool has to write sizes
up front.

## Why not the platform zip APIs

iOS has none. `java.util.zip.ZipFile` does not report a file's type, does not check local headers
and reads zip64 silently. Both readers parse the format themselves and use the system zlib to
inflate. Apple's Compression framework is not used because it does not report how much input it
consumed, so bytes after a compressed stream would go unnoticed.

## Guarantees

- The whole archive is checked before anything is written.
- The destination must not exist. On any failure it is removed.
- No entry is written past its signed size. The total is limited to 512 MiB by default.
- Free space is checked first, keeping 50 MiB in reserve. If the platform cannot say, unpacking
  goes ahead.
- Each file is synced. Directory entries are not.

A process killed while unpacking leaves a partial destination. The caller must unpack into a
staging directory, never straight into a slot, and remove leftovers at start-up.

## Results

`OK`, `DESTINATION_EXISTS`, `TOO_LARGE`, `DISK_FULL`, `IO_FAILURE`, `CORRUPT`, `HEADER_MISMATCH`,
`ENCRYPTED`, `ZIP64`, `UNSUPPORTED`, `NOT_REGULAR`, `UNSAFE_PATH`, `EXTRA_ENTRY`,
`MISSING_ENTRY`, `DUPLICATE_ENTRY`, `SIZE_MISMATCH`.

On iOS the free-space check uses a required-reason API, so the app's privacy manifest has to
declare disk-space access.
