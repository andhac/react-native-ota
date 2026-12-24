"""Writes the archive corpus shared by the Android and iOS extractor tests.

Run from this directory: `python3 -I generate.py`. Archives are assembled byte by byte so that
every header field can be wrong on its own.
"""

import hashlib
import io
import json
import struct
import zipfile
import zlib

BUNDLE = b"bundle content, long enough to compress. " * 20
ICON = bytes(range(64))
NOTE = b"nested asset with a non-ASCII name"
LARGE = b"0123456789abcdef" * 20000  # several output buffers from very little input

NOTE_PATH = "assets/img/\u00e9.txt"
BASE = {"bundle.hbc": BUNDLE, "assets/icon.png": ICON, NOTE_PATH: NOTE}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def write_manifest(name, files):
    manifest = {
        "schemaVersion": 1,
        "releaseId": "rel-zip",
        "sequence": 1,
        "runtimeVersion": "1.0.0",
        "package": {"size": 1, "sha256": "0" * 64},
        "bundle": {"file": "bundle.hbc", "sha256": sha(files["bundle.hbc"]), "size": len(files["bundle.hbc"])},
        "assets": [
            {"path": path, "sha256": sha(data), "size": len(data)}
            for path, data in files.items()
            if path != "bundle.hbc"
        ],
    }
    with open(name, "w", encoding="utf-8") as out:
        json.dump(manifest, out, ensure_ascii=False, sort_keys=True)
        out.write("\n")


def deflate(data):
    compressor = zlib.compressobj(9, zlib.DEFLATED, -15)
    return compressor.compress(data) + compressor.flush()


class Entry:
    def __init__(self, name, data, method=8, **options):
        self.name = name if isinstance(name, bytes) else name.encode("utf-8")
        payload = options.get("payload")
        if payload is None:
            payload = deflate(data) if method == 8 else data
        self.payload = payload
        flags = 0x800 if any(byte > 127 for byte in self.name) else 0
        self.central = {
            "flags": flags,
            "method": method,
            "crc": zlib.crc32(data),
            "csize": len(payload),
            "usize": len(data),
            "name": self.name,
            "extra": b"",
            "comment": b"",
            "attributes": 0o100644 << 16,
            "made_by": 3 << 8 | 20,
            "disk": 0,
            "offset": None,
        }
        self.central.update(options.get("central", {}))
        # The local header repeats the central one unless a case says otherwise.
        self.local = {key: self.central[key] for key in ("flags", "method", "crc", "csize", "usize", "name")}
        self.local["extra"] = b""
        self.local.update(options.get("local", {}))

    def local_bytes(self):
        h = self.local
        return (
            struct.pack(
                "<IHHHHHIIIHH", 0x04034B50, 20, h["flags"], h["method"], 0, 0x21,
                h["crc"], h["csize"], h["usize"], len(h["name"]), len(h["extra"]),
            )
            + h["name"]
            + h["extra"]
            + self.payload
        )

    def central_bytes(self, offset):
        h = self.central
        return (
            struct.pack(
                "<IHHHHHHIIIHHHHHII", 0x02014B50, h["made_by"], 20, h["flags"], h["method"], 0, 0x21,
                h["crc"], h["csize"], h["usize"], len(h["name"]), len(h["extra"]), len(h["comment"]),
                h["disk"], 0, h["attributes"], offset if h["offset"] is None else h["offset"],
            )
            + h["name"]
            + h["extra"]
            + h["comment"]
        )


def archive(entries, *, order=None, prefix=b"", gap=b"", suffix=b"", comment=b"", eocd=None, before_eocd=b""):
    body = prefix
    offsets = []
    for index, entry in enumerate(entries):
        if index == 1:
            body += gap
        offsets.append(len(body))
        body += entry.local_bytes()
    directory = b"".join(
        entries[i].central_bytes(offsets[i]) for i in (order or range(len(entries)))
    )
    fields = {
        "disk": 0,
        "cd_disk": 0,
        "here": len(entries),
        "total": len(entries),
        "cd_size": len(directory),
        "cd_offset": len(body),
        "comment_length": len(comment),
    }
    fields.update(eocd or {})
    end = struct.pack(
        "<IHHHHIIH", 0x06054B50, fields["disk"], fields["cd_disk"], fields["here"], fields["total"],
        fields["cd_size"], fields["cd_offset"], fields["comment_length"],
    )
    return body + directory + before_eocd + end + comment + suffix


def base(**overrides):
    """The three expected entries; `overrides` replaces options for `bundle`, `icon` or `note`."""
    bundle = Entry("bundle.hbc", BUNDLE, **overrides.get("bundle", {}))
    icon = Entry("assets/icon.png", ICON, **overrides.get("icon", {"method": 0}))
    note = Entry(NOTE_PATH, NOTE, **overrides.get("note", {}))
    return [bundle, icon, note]


CASES = []


def case(name, expected, data, manifest="base.json"):
    with open(f"{name}.zip", "wb") as out:
        out.write(data)
    CASES.append(f"{name}.zip {manifest} {expected}")


def zip64_extra():
    return struct.pack("<HHQQ", 1, 16, 0, 0)


write_manifest("base.json", BASE)
large = {"bundle.hbc": BUNDLE, "assets/large.bin": LARGE}
write_manifest("large.json", large)
android = {"bundle.hbc": BUNDLE, "raw/keep.xml": NOTE, "drawable-mdpi/src_icon.png": ICON}
write_manifest("android.json", android)

# Accepted.
case("ok-mixed", "OK", archive(base()))
case("ok-stored", "OK", archive(base(bundle={"method": 0}, icon={"method": 0}, note={"method": 0})))
case("ok-directory-order-differs", "OK", archive(base(), order=[2, 0, 1]))
case("ok-no-unix-mode", "OK", archive(base(bundle={"central": {"attributes": 0, "made_by": 20}})))
case(
    "ok-local-extra-differs",
    "OK",
    archive(base(bundle={"local": {"extra": struct.pack("<HHB", 0x5455, 1, 0)}})),
)
case("ok-large", "OK", archive([Entry("bundle.hbc", BUNDLE), Entry("assets/large.bin", LARGE)]), "large.json")

case("ok-android-folders", "OK", archive([Entry(path, data) for path, data in android.items()]), "android.json")

buffer = io.BytesIO()
with zipfile.ZipFile(buffer, "w", zipfile.ZIP_DEFLATED) as library:
    for path, data in BASE.items():
        library.writestr(zipfile.ZipInfo(path, (1980, 1, 1, 0, 0, 0)), data, zipfile.ZIP_DEFLATED)
case("ok-python-zipfile", "OK", buffer.getvalue())

# Names.
extra = Entry("assets/extra.txt", b"extra")
case("extra-entry", "EXTRA_ENTRY", archive(base() + [extra]))
case("extra-entry-differs-in-case", "EXTRA_ENTRY", archive(base() + [Entry("assets/ICON.png", ICON)]))
case("extra-manifest", "EXTRA_ENTRY", archive(base() + [Entry("manifest.json", b"{}")]))
case("missing-entry", "MISSING_ENTRY", archive(base()[:2]))
case("no-entries", "MISSING_ENTRY", archive([]))
case("duplicate-entry", "DUPLICATE_ENTRY", archive(base() + [Entry("assets/icon.png", ICON)]))
for label, path in [
    ("traversal", "../bundle.hbc"),
    ("traversal-inside", "assets/../../escape"),
    ("absolute", "/bundle.hbc"),
    ("dot-segment", "./bundle.hbc"),
    ("backslash", "assets\\icon.png"),
    ("nul", "bundle.hbc\x00"),
    ("invalid-utf8", b"assets/\xff"),
]:
    case(f"name-{label}", "UNSAFE_PATH", archive(base() + [Entry(path, b"x")]))

# File types.
for label, mode in [("symlink", 0o120777), ("fifo", 0o010644), ("device", 0o020644), ("directory-mode", 0o040755)]:
    case(f"type-{label}", "NOT_REGULAR", archive(base(icon={"method": 0, "central": {"attributes": mode << 16}})))
case(
    "type-dos-directory",
    "NOT_REGULAR",
    archive(base(icon={"method": 0, "central": {"attributes": 0x10, "made_by": 20}})),
)
case("type-directory-entry", "NOT_REGULAR", archive(base() + [Entry("assets/", b"", 0)]))

# Encryption, zip64 and other features outside the supported set.
for label, flags in [("flag", 0x1), ("strong", 0x41), ("directory", 0x2000)]:
    case(f"encrypted-{label}", "ENCRYPTED", archive(base(bundle={"central": {"flags": flags}})))
case("encrypted-aes", "ENCRYPTED", archive(base(bundle={"central": {"method": 99}})))
locator = struct.pack("<IIQI", 0x07064B50, 0, 0, 1)
case("zip64-locator", "ZIP64", archive(base(), before_eocd=locator))
case("zip64-entry-count", "ZIP64", archive(base(), eocd={"here": 0xFFFF, "total": 0xFFFF}))
case("zip64-directory-offset", "ZIP64", archive(base(), eocd={"cd_offset": 0xFFFFFFFF}))
case("zip64-entry-size", "ZIP64", archive(base(bundle={"central": {"usize": 0xFFFFFFFF}})))
case("zip64-entry-offset", "ZIP64", archive(base(bundle={"central": {"offset": 0xFFFFFFFF}})))
case("zip64-extra-central", "ZIP64", archive(base(bundle={"central": {"extra": zip64_extra()}})))
case("zip64-extra-local", "ZIP64", archive(base(bundle={"local": {"extra": zip64_extra()}})))
case("data-descriptor", "UNSUPPORTED", archive(base(bundle={"central": {"flags": 0x8}})))
case("method-bzip2", "UNSUPPORTED", archive(base(bundle={"central": {"method": 12}})))
case("entry-comment", "UNSUPPORTED", archive(base(bundle={"central": {"comment": b"hi"}})))
case("multi-disk", "UNSUPPORTED", archive(base(), eocd={"disk": 1, "cd_disk": 1}))
case("entry-on-other-disk", "UNSUPPORTED", archive(base(bundle={"central": {"disk": 1}})))

# Sizes.
case("size-differs-from-manifest", "SIZE_MISMATCH", archive(base(bundle={"central": {"usize": len(BUNDLE) + 1}})))
case(
    "size-bomb",
    "SIZE_MISMATCH",
    archive(base(bundle={"payload": deflate(BUNDLE + b"\x00" * 200000), "central": {"usize": len(BUNDLE)}})),
)
case("size-deflate-short", "SIZE_MISMATCH", archive(base(bundle={"payload": deflate(BUNDLE[:-1])})))
case(
    "size-stored-differs",
    "SIZE_MISMATCH",
    archive(base(icon={"method": 0, "payload": ICON + b"x"})),
)

# Damaged data. The last entry is hit where possible, after others were already written.
case("data-wrong-crc", "CORRUPT", archive(base(note={"central": {"crc": zlib.crc32(NOTE) ^ 1}})))
case("data-deflate-garbage", "CORRUPT", archive(base(note={"payload": b"\xff" * 16})))
case("data-deflate-truncated", "CORRUPT", archive(base(note={"payload": deflate(NOTE)[:-1]})))
case("data-deflate-trailing-byte", "CORRUPT", archive(base(note={"payload": deflate(NOTE) + b"x"})))
case("data-deflate-trailing-bytes", "CORRUPT", archive(base(note={"payload": deflate(NOTE) + b"GARBAGE" * 8})))

# Damaged structure.
good = archive(base())
case("structure-empty-file", "CORRUPT", b"")
case("structure-not-a-zip", "CORRUPT", b"not a zip archive" * 4)
case("structure-truncated", "CORRUPT", good[:-1])
case("structure-prefix", "CORRUPT", archive(base(), prefix=b"x" * 8))
case("structure-hidden-entry", "CORRUPT", archive(base(), gap=Entry("assets/hidden", b"hidden").local_bytes()))
case("structure-trailing-data", "CORRUPT", archive(base(), suffix=b"x"))
case("structure-archive-comment", "CORRUPT", archive(base(), comment=b"hello"))
case("structure-directory-size", "CORRUPT", archive(base(), eocd={"cd_size": 10}))
case("structure-count-too-small", "CORRUPT", archive(base(), eocd={"here": 2, "total": 2}))
case("structure-count-too-large", "CORRUPT", archive(base(), eocd={"here": 4, "total": 4}))
case("structure-offset-past-end", "CORRUPT", archive(base(note={"central": {"offset": 1 << 30}})))
case("structure-overlapping-entries", "CORRUPT", archive(base(note={"central": {"offset": 0}})))
case("structure-entry-past-directory", "CORRUPT", archive(base(note={"central": {"csize": 1 << 20}, "local": {"csize": 1 << 20}})))
bad_extra = struct.pack("<HH", 0x5455, 100)
case("structure-extra-field", "CORRUPT", archive(base(bundle={"central": {"extra": bad_extra}})))

# The local header disagrees with the central directory.
for label, override in [
    ("name", {"name": b"bundle.hbd"}),
    ("name-length", {"name": b"bundle.hbc2"}),
    ("method", {"method": 0}),
    ("flags", {"flags": 0x8}),
    ("crc", {"crc": 0}),
    ("compressed-size", {"csize": 1}),
    ("size", {"usize": 1}),
]:
    case(f"local-{label}", "HEADER_MISMATCH", archive(base(bundle={"local": override})))

with open("cases.txt", "w", encoding="utf-8") as out:
    out.write("# archive manifest expected\n" + "\n".join(CASES) + "\n")
print(len(CASES), "cases")
