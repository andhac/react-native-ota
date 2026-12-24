// The picture of a published release, so that the screen shows it came with the download: a
// coloured square with as many white bars as the version number (at most eight).

import { crc32, deflateSync } from 'node:zlib';

const SIZE = 192;
const COLOURS = [
  [21, 128, 61],
  [185, 28, 28],
  [126, 34, 206],
  [194, 65, 12],
  [15, 118, 110],
  [190, 24, 93],
];
const SIGNATURE = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);

function chunk(type, data) {
  const length = Buffer.alloc(4);
  length.writeUInt32BE(data.length);
  const body = Buffer.concat([Buffer.from(type, 'ascii'), data]);
  const check = Buffer.alloc(4);
  check.writeUInt32BE(crc32(body));
  return Buffer.concat([length, body, check]);
}

export function releasePicture(number) {
  const colour = COLOURS[number % COLOURS.length];
  const bars = Math.min(Math.max(number, 1), 8);
  // One filter byte, then three bytes a pixel.
  const row = Buffer.alloc(1 + SIZE * 3);
  const slot = SIZE / bars;
  for (let x = 0; x < SIZE; x += 1) {
    const white = x % slot >= slot / 4 && x % slot < (slot * 3) / 4;
    row.set(white ? [255, 255, 255] : colour, 1 + x * 3);
  }
  const header = Buffer.alloc(13);
  header.writeUInt32BE(SIZE, 0);
  header.writeUInt32BE(SIZE, 4);
  header.set([8, 2, 0, 0, 0], 8);
  const pixels = Buffer.concat(Array.from({ length: SIZE }, () => row));
  return Buffer.concat([
    SIGNATURE,
    chunk('IHDR', header),
    chunk('IDAT', deflateSync(pixels)),
    chunk('IEND', Buffer.alloc(0)),
  ]);
}
