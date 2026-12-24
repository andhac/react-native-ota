// Writes the zip the devices' strict reader accepts (ARCHIVE_EXTRACTOR.md): one entry per file,
// sizes and CRC up front, no directory entries, data descriptors, comments or zip64.

import { crc32, deflateRawSync } from 'node:zlib';

const UTF8_NAMES = 0x0800;
const VERSION = 20;
const MADE_BY_UNIX = (3 << 8) | VERSION;
const REGULAR_FILE = (0o100644 << 16) >>> 0;
// 1 January 1980, so the same files make the same package.
const DOS_DATE = 0x0021;
const LIMIT = 0xffff_fffe;

/** `files` is a `Map` of entry name to `Buffer`. */
export function writeZip(files) {
  if (files.size > 0xfffe) throw new Error('too many files for a zip without zip64');
  const local = [];
  const central = [];
  let offset = 0;
  for (const name of [...files.keys()].sort()) {
    const data = files.get(name);
    const nameBytes = Buffer.from(name);
    const deflated = deflateRawSync(data, { level: 9 });
    const method = deflated.length < data.length ? 8 : 0;
    const body = method === 8 ? deflated : data;
    if (data.length > LIMIT || offset > LIMIT) throw new Error('too large without zip64');

    // The fields the local header and the directory record share.
    const common = Buffer.alloc(26);
    common.writeUInt16LE(VERSION, 0);
    common.writeUInt16LE(UTF8_NAMES, 2);
    common.writeUInt16LE(method, 4);
    common.writeUInt16LE(DOS_DATE, 8);
    common.writeUInt32LE(crc32(data), 10);
    common.writeUInt32LE(body.length, 14);
    common.writeUInt32LE(data.length, 18);
    common.writeUInt16LE(nameBytes.length, 22);

    const header = Buffer.alloc(4);
    header.writeUInt32LE(0x04034b50, 0);
    local.push(header, common, nameBytes, body);

    const record = Buffer.alloc(6);
    record.writeUInt32LE(0x02014b50, 0);
    record.writeUInt16LE(MADE_BY_UNIX, 4);
    const tail = Buffer.alloc(14);
    tail.writeUInt32LE(REGULAR_FILE, 6);
    tail.writeUInt32LE(offset, 10);
    central.push(record, common, tail, nameBytes);

    offset += 30 + nameBytes.length + body.length;
  }

  const directory = Buffer.concat(central);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(files.size, 8);
  end.writeUInt16LE(files.size, 10);
  end.writeUInt32LE(directory.length, 12);
  end.writeUInt32LE(offset, 16);
  return Buffer.concat([...local, directory, end]);
}
