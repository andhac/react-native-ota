import { createHash, createPublicKey, verify } from 'node:crypto';
import { readdirSync, readFileSync, rmSync, statSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { crc32 } from 'node:zlib';
import { describe, expect, it } from 'vitest';

import { canonicalize } from './canonical.mjs';
import { createKeys, loadPrivateKey, publicKeyHex } from './keys.mjs';
import { createRelease, listReleases, nextLabel } from './releases.mjs';
import { keys, readZip, sampleFiles, sampleRelease, temporaryDirectories } from './testing.mjs';

const directory = temporaryDirectories();
const sha256 = (bytes) => createHash('sha256').update(bytes).digest('hex');
const read = (release, name) => readFileSync(path.join(release.directory, name));

describe('a published release', () => {
  it('is signed over the canonical manifest', () => {
    const release = sampleRelease(directory(), 'v2');
    const canonical = Buffer.from(canonicalize(read(release, 'manifest.json')));
    const signature = Buffer.from(read(release, 'manifest.json.sig').toString(), 'base64');
    expect(verify(null, canonical, createPublicKey(keys.privateKey), signature)).toBe(true);
  });

  it('describes exactly the files in its package', () => {
    const release = sampleRelease(directory(), 'v2');
    const archive = read(release, 'package.zip');
    const manifest = JSON.parse(read(release, 'manifest.json'));
    const entries = readZip(archive);
    const listed = [{ ...manifest.bundle, path: manifest.bundle.file }, ...manifest.assets];

    expect(manifest.releaseId).toBe(release.id);
    expect(manifest.package).toEqual({ sha256: sha256(archive), size: archive.length });
    expect([...entries.keys()].sort()).toEqual(listed.map((file) => file.path).sort());
    for (const file of listed) {
      const entry = entries.get(file.path);
      expect(entry.data).toEqual(sampleFiles('v2').get(file.path));
      expect({ size: file.size, sha256: file.sha256 }).toEqual({
        size: entry.data.length,
        sha256: sha256(entry.data),
      });
      expect(entry.size).toBe(file.size);
      expect(entry.crc).toBe(crc32(entry.data));
      // No data descriptor and no encryption.
      expect(entry.flags & 0x9).toBe(0);
    }
  });

  it('refuses what the devices would', () => {
    const root = directory();
    const files = (name, data) => new Map([...sampleFiles('v2'), [name, data]]);
    expect(() => sampleRelease(root, 'v2', { files: files('raw/empty', Buffer.alloc(0)) })).toThrow(
      /empty/,
    );
    for (const name of ['drawable/a.png', 'raw/a/b.png', 'other/a.png', 'manifest.json']) {
      expect(() => sampleRelease(root, 'v2', { files: files(name, Buffer.from('x')) })).toThrow();
    }
    expect(() => sampleRelease(root, 'v2', { files: new Map() })).toThrow(/bundle.hbc/);
    expect(() => sampleRelease(root, 'v2', { runtimeVersion: '../1' })).toThrow(/usable/);
    expect(listReleases(root, 'android')).toEqual([]);
  });

  it('gets a sequence that rises, also after the folder is deleted', () => {
    const root = directory();
    const now = 1_700_000_000_000;
    const first = sampleRelease(root, 'v2', { now });
    const second = sampleRelease(root, 'v3', { now });
    rmSync(root, { recursive: true });
    const third = sampleRelease(root, 'v2', { now: now + 5000 });
    expect([first.sequence, second.sequence, third.sequence]).toEqual([
      1_700_000_000, 1_700_000_001, 1_700_000_005,
    ]);
  });

  it('is labelled after the ones before it, per platform and runtime version', () => {
    const root = directory();
    expect(nextLabel(root, 'android', '1.0.0')).toBe('v2');
    sampleRelease(root, 'v2');
    expect(nextLabel(root, 'android', '1.0.0')).toBe('v3');
    expect(nextLabel(root, 'ios', '1.0.0')).toBe('v2');
    expect(nextLabel(root, 'android', '2.0.0')).toBe('v2');
  });

  it('leaves no half-written folder behind', () => {
    const root = directory();
    sampleRelease(root, 'v2');
    expect(readdirSync(path.join(root, 'android', '1.0.0'))).toHaveLength(1);
  });

  it('needs a known platform', () => {
    expect(() =>
      createRelease({ root: directory(), platform: 'web', runtimeVersion: '1', label: 'v2' }),
    ).toThrow(/platform/);
  });
});

describe('the development key', () => {
  it('is written once, readable only by its owner', () => {
    const where = path.join(directory(), '.dev-keys');
    const hex = createKeys(where);
    expect(statSync(path.join(where, 'private-key.pem')).mode & 0o777).toBe(0o600);
    expect(readFileSync(path.join(where, 'public-key.hex'), 'utf8')).toBe(`${hex}\n`);
    expect(publicKeyHex(loadPrivateKey(where))).toBe(hex);
    expect(() => createKeys(where)).toThrow(/--force/);
    expect(publicKeyHex(loadPrivateKey(where))).toBe(hex);
    expect(createKeys(where, { force: true })).not.toBe(hex);
    writeFileSync(path.join(where, 'public-key.hex'), `${hex}\n`);
    expect(() => loadPrivateKey(where)).toThrow(/public half/);
  });
});
