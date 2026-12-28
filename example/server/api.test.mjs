import { readFileSync } from 'node:fs';
import { createPublicKey, verify } from 'node:crypto';
import path from 'node:path';
import { afterEach, beforeEach, describe, expect, it } from 'vitest';

import { createUpdateServer, listen, parseRange } from './api.mjs';
import { canonicalize } from './canonical.mjs';
import { writeOffer } from './releases.mjs';
import { keys, sampleRelease, temporaryDirectories } from './testing.mjs';

const directory = temporaryDirectories();
let root;
let server;
let origin;

beforeEach(async () => {
  root = directory();
  server = createUpdateServer({ root, log: () => {} });
  const { port } = await listen(server, 0);
  origin = `http://127.0.0.1:${port}`;
});

afterEach(async () => {
  server.closeAllConnections();
  await new Promise((resolve) => server.close(resolve));
});

async function check(changes = {}) {
  const query = new URLSearchParams({
    app_id: 'rnota-example',
    channel: 'production',
    platform: 'android',
    runtime_version: '1.0.0',
    binary_version: '1.0+1',
    current_release: 'embedded',
    ...changes,
  });
  const response = await fetch(`${origin}/v1/device/update?${query}`);
  return response.json();
}

const verifies = ({ manifest, signature }) =>
  verify(
    null,
    Buffer.from(canonicalize(manifest)),
    createPublicKey(keys.privateKey),
    Buffer.from(signature, 'base64'),
  );

describe('POST /v1/device/events', () => {
  it('takes a report', async () => {
    const response = await fetch(`${origin}/v1/device/events`, { method: 'POST', body: '{}' });
    expect(response.status).toBe(202);
  });
});

describe('GET /v1/device/update', () => {
  it('marks the release as the offer says', async () => {
    sampleRelease(root, 'v2');
    writeOffer(root, { offer: 'latest', mandatory: true, installMode: 'IMMEDIATE' });

    expect((await check()).release).toMatchObject({ mandatory: true, install_mode: 'IMMEDIATE' });
  });

  it('offers the newest release of the runtime version', async () => {
    expect(await check()).toEqual({ action: 'none' });
    sampleRelease(root, 'v2');
    const newest = sampleRelease(root, 'v3');
    sampleRelease(root, 'v4', { runtimeVersion: '2.0.0' });

    const answer = await check();
    expect(answer.action).toBe('update');
    expect(answer.release).toMatchObject({
      id: newest.id,
      runtime_version: '1.0.0',
      mandatory: false,
      install_mode: 'ON_NEXT_RESTART',
      package: { url: `${origin}/v1/packages/android/${newest.id}/package.zip` },
      manifest: readFileSync(path.join(newest.directory, 'manifest.json'), 'utf8'),
    });
    expect(verifies(answer.release)).toBe(true);
  });

  it('has nothing for the release that is running, another app or another platform', async () => {
    const release = sampleRelease(root, 'v2');
    expect(await check({ current_release: release.id })).toEqual({ action: 'none' });
    expect(await check({ app_id: 'other' })).toEqual({ action: 'none' });
    expect(await check({ channel: 'beta' })).toEqual({ action: 'none' });
    expect(await check({ platform: 'ios' })).toEqual({ action: 'none' });
    const bad = await fetch(`${origin}/v1/device/update?platform=web`);
    expect(bad.status).toBe(400);
  });

  it('offers what it is switched to, without a restart', async () => {
    const old = sampleRelease(root, 'v2');
    sampleRelease(root, 'v3');
    const other = sampleRelease(root, 'v4', { runtimeVersion: '2.0.0' });

    writeOffer(root, { offer: old.id });
    expect((await check()).release.id).toBe(old.id);
    writeOffer(root, { offer: 'none' });
    expect(await check()).toEqual({ action: 'none' });
    writeOffer(root, { offer: 'rollback', toRelease: old.id });
    expect(await check()).toEqual({ action: 'rollback', to_release: old.id });
    writeOffer(root, { offer: other.id });
    expect((await check()).release).toMatchObject({ id: other.id, runtime_version: '2.0.0' });
    writeOffer(root, { offer: 'latest', badSignature: true });
    expect(verifies((await check()).release)).toBe(false);
  });
});

describe('the package', () => {
  let url;
  let bytes;
  let etag;

  beforeEach(async () => {
    const release = sampleRelease(root, 'v2');
    bytes = readFileSync(path.join(release.directory, 'package.zip'));
    url = `${origin}/v1/packages/android/${release.id}/package.zip`;
    etag = (await fetch(url, { method: 'HEAD' })).headers.get('etag');
  });

  const get = async (headers) => {
    const response = await fetch(url, { headers });
    return { response, body: Buffer.from(await response.arrayBuffer()) };
  };

  it('is a zip with a strong ETag', async () => {
    const { response, body } = await get({});
    expect(response.status).toBe(200);
    expect(response.headers.get('content-type')).toBe('application/zip');
    expect(response.headers.get('content-length')).toBe(String(bytes.length));
    expect(response.headers.get('accept-ranges')).toBe('bytes');
    expect(etag).toMatch(/^"[0-9a-f]{64}"$/);
    expect(body).toEqual(bytes);
  });

  it('continues a download when the file is the same', async () => {
    const { response, body } = await get({ range: 'bytes=10-', 'if-range': etag });
    expect(response.status).toBe(206);
    expect(response.headers.get('content-range')).toBe(
      `bytes 10-${bytes.length - 1}/${bytes.length}`,
    );
    expect(response.headers.get('etag')).toBe(etag);
    expect(body).toEqual(bytes.subarray(10));
  });

  it('sends everything when the file has changed', async () => {
    const { response, body } = await get({ range: 'bytes=10-', 'if-range': '"other"' });
    expect(response.status).toBe(200);
    expect(body).toEqual(bytes);
  });

  it('refuses a range past the end', async () => {
    const { response } = await get({ range: `bytes=${bytes.length}-` });
    expect(response.status).toBe(416);
    expect(response.headers.get('content-range')).toBe(`bytes */${bytes.length}`);
  });

  it('can be sent slowly', async () => {
    writeOffer(root, { bytesPerSecond: bytes.length * 4 });
    const started = Date.now();
    const { body } = await get({});
    expect(body).toEqual(bytes);
    expect(Date.now() - started).toBeGreaterThan(150);
  });

  it('is found only by a release id', async () => {
    for (const bad of ['nothing', '..%2F..%2Fsequence.json']) {
      const response = await fetch(`${origin}/v1/packages/android/${bad}/package.zip`);
      expect(response.status).toBe(404);
    }
  });
});

describe('parseRange', () => {
  it('reads one byte range', () => {
    expect(parseRange('bytes=0-3', 10)).toEqual({ start: 0, end: 3 });
    expect(parseRange('bytes=4-', 10)).toEqual({ start: 4, end: 9 });
    expect(parseRange('bytes=-4', 10)).toEqual({ start: 6, end: 9 });
    expect(parseRange('bytes=2-99', 10)).toEqual({ start: 2, end: 9 });
    expect(parseRange('bytes=10-', 10)).toBe('unsatisfiable');
  });

  it('ignores what it does not understand', () => {
    for (const header of [undefined, 'bytes=-', 'bytes=5-2', 'bytes=0-1,3-4', 'items=0-1']) {
      expect(parseRange(header, 10)).toBeNull();
    }
  });
});
