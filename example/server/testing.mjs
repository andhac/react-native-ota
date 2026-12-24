// Helpers for the server's tests.

import { generateKeyPairSync } from 'node:crypto';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { inflateRawSync } from 'node:zlib';
import { afterEach } from 'vitest';

import { createRelease } from './releases.mjs';

/** A function that makes an empty directory, removed after each test. */
export function temporaryDirectories() {
  const made = [];
  afterEach(() => {
    for (const directory of made.splice(0)) rmSync(directory, { recursive: true, force: true });
  });
  return () => {
    const directory = mkdtempSync(path.join(tmpdir(), 'rnota-server-'));
    made.push(directory);
    return directory;
  };
}

export const keys = generateKeyPairSync('ed25519');

/** Stands for a bundle and its assets: no test here needs Metro or Hermes. */
export function sampleFiles(label) {
  return new Map([
    ['bundle.hbc', Buffer.from(`bytecode of ${label} `.repeat(400))],
    ['drawable-mdpi/release.png', Buffer.from([1, 2, 3, 4, 5])],
    ['raw/keep.xml', Buffer.from('<resources/>')],
  ]);
}

export function sampleRelease(root, label, options = {}) {
  return createRelease({
    root,
    platform: 'android',
    runtimeVersion: '1.0.0',
    label,
    files: sampleFiles(label),
    privateKey: keys.privateKey,
    ...options,
  });
}

/** The entries of a zip without comments, by name. */
export function readZip(archive) {
  const end = archive.subarray(-22);
  const entries = new Map();
  let at = end.readUInt32LE(16);
  for (let index = 0; index < end.readUInt16LE(10); index += 1) {
    const flags = archive.readUInt16LE(at + 8);
    const method = archive.readUInt16LE(at + 10);
    const compressed = archive.readUInt32LE(at + 20);
    const size = archive.readUInt32LE(at + 24);
    const nameLength = archive.readUInt16LE(at + 28);
    const offset = archive.readUInt32LE(at + 42);
    const name = archive.toString('utf8', at + 46, at + 46 + nameLength);
    const start = offset + 30 + nameLength;
    const body = archive.subarray(start, start + compressed);
    const data = method === 8 ? inflateRawSync(body) : Buffer.from(body);
    entries.set(name, { data, size, flags, crc: archive.readUInt32LE(at + 16) });
    at += 46 + nameLength;
  }
  return entries;
}
