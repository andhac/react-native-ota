// The update server the example app asks. It listens on this machine only, and reads what to offer
// on every request, so it can be switched while running.

import { createReadStream, readFileSync, statSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import path from 'node:path';

import { listReleases, PLATFORMS, readOffer } from './releases.mjs';

export const APP_ID = 'rnota-example';
export const CHANNEL = 'production';
const HOST = '127.0.0.1';
const LOOPBACK = /^(127\.0\.0\.1|localhost)(:[0-9]+)?$/;
const PACKAGE_PATH =
  /^\/v1\/packages\/(android|ios)\/([A-Za-z0-9][A-Za-z0-9._-]{0,63})\/package\.zip$/;
const THROTTLE_TICK = 100;
const MAX_REPORT = 64 * 1024;

function sendJson(response, status, body) {
  const bytes = Buffer.from(JSON.stringify(body));
  response.writeHead(status, {
    'content-type': 'application/json; charset=utf-8',
    'content-length': bytes.length,
    'cache-control': 'no-store',
  });
  response.end(response.req.method === 'HEAD' ? undefined : bytes);
}

/** A signature that has the right shape and does not verify. */
function spoil(signature) {
  const bytes = Buffer.from(signature, 'base64');
  bytes[0] ^= 1;
  return bytes.toString('base64');
}

/** The answer to `GET /v1/device/update`. */
export function answerCheck(root, query, origin) {
  const platform = query.get('platform');
  const runtimeVersion = query.get('runtime_version');
  const current = query.get('current_release');
  const none = { action: 'none' };
  if (query.get('app_id') !== APP_ID || query.get('channel') !== CHANNEL) return none;

  const { offer, badSignature, toRelease, mandatory, installMode } = readOffer(root);
  if (offer === 'none') return none;
  if (offer === 'rollback') return { action: 'rollback', to_release: toRelease };

  const releases = listReleases(root, platform);
  // Naming a release offers it whatever the app runs, also one built for another runtime version.
  const release =
    offer === 'latest'
      ? releases.filter((candidate) => candidate.runtimeVersion === runtimeVersion).at(-1)
      : releases.find((candidate) => candidate.id === offer);
  if (!release || (offer === 'latest' && release.id === current)) return none;

  const read = (name) => readFileSync(path.join(release.directory, name), 'utf8');
  const signature = read('manifest.json.sig').trim();
  return {
    action: 'update',
    release: {
      id: release.id,
      runtime_version: release.runtimeVersion,
      mandatory,
      install_mode: installMode,
      package: { url: `${origin}/v1/packages/${platform}/${release.id}/package.zip` },
      manifest: read('manifest.json'),
      signature: badSignature ? spoil(signature) : signature,
    },
  };
}

/** `{start, end}`, `'unsatisfiable'`, or null to send the whole file. */
export function parseRange(header, size) {
  const match = /^bytes=([0-9]*)-([0-9]*)$/.exec(header ?? '');
  if (!match || (match[1] === '' && match[2] === '')) return null;
  const [, first, last] = match;
  if (first !== '' && last !== '' && Number(last) < Number(first)) return null;
  const start = first === '' ? Math.max(size - Number(last), 0) : Number(first);
  const end = first === '' || last === '' ? size - 1 : Math.min(Number(last), size - 1);
  return start > end || start >= size ? 'unsatisfiable' : { start, end };
}

/** Sends the bytes a little at a time, so there is time to cancel or to stop the server. */
function sendSlowly(response, bytes, bytesPerSecond) {
  const step = Math.max(1, Math.floor((bytesPerSecond * THROTTLE_TICK) / 1000));
  let sent = 0;
  const timer = setInterval(() => {
    response.write(bytes.subarray(sent, sent + step));
    sent += step;
    if (sent >= bytes.length) {
      clearInterval(timer);
      response.end();
    }
  }, THROTTLE_TICK);
  response.on('close', () => clearInterval(timer));
}

function sendPackage(root, request, response, platform, id) {
  const release = listReleases(root, platform).find((candidate) => candidate.id === id);
  if (!release) return sendJson(response, 404, { error: 'no such release' });
  const file = path.join(release.directory, 'package.zip');
  const { size } = statSync(file);
  // A strong validator, without which a client starts again instead of resuming.
  const etag = `"${createHash('sha256').update(readFileSync(file)).digest('hex')}"`;

  const ifRange = request.headers['if-range'];
  const range =
    ifRange === undefined || ifRange === etag ? parseRange(request.headers.range, size) : null;
  if (range === 'unsatisfiable') {
    response.writeHead(416, { 'content-range': `bytes */${size}`, 'content-length': 0 });
    return response.end();
  }

  const { start, end } = range ?? { start: 0, end: size - 1 };
  response.writeHead(range ? 206 : 200, {
    'content-type': 'application/zip',
    'content-length': end - start + 1,
    'accept-ranges': 'bytes',
    etag,
    ...(range ? { 'content-range': `bytes ${start}-${end}/${size}` } : {}),
  });
  if (request.method === 'HEAD') return response.end();

  const { bytesPerSecond } = readOffer(root);
  if (bytesPerSecond > 0) {
    return sendSlowly(response, readFileSync(file).subarray(start, end + 1), bytesPerSecond);
  }
  createReadStream(file, { start, end }).pipe(response);
}

/** Prints a usage report and says it was taken. */
function takeReport(request, response, log) {
  const chunks = [];
  let size = 0;
  request.on('data', (chunk) => {
    size += chunk.length;
    if (size <= MAX_REPORT) chunks.push(chunk);
  });
  request.on('end', () => {
    if (size > MAX_REPORT) return sendJson(response, 413, { error: 'too large' });
    log(`report: ${Buffer.concat(chunks).toString('utf8')}`);
    return sendJson(response, 202, {});
  });
}

export function createUpdateServer({ root, log = console.log }) {
  return createServer((request, response) => {
    const { range, 'if-range': ifRange, host = '' } = request.headers;
    const line = `${request.method} ${request.url} range=${range ?? '-'} if-range=${ifRange ?? '-'}`;
    response.on('close', () => {
      const cut = response.writableFinished ? '' : ' (connection closed early)';
      log(`${new Date().toISOString()} ${line} -> ${response.statusCode}${cut}`);
    });
    try {
      if (request.method === 'POST' && request.url === '/v1/device/events') {
        return takeReport(request, response, log);
      }
      if (request.method !== 'GET' && request.method !== 'HEAD') {
        return sendJson(response, 405, { error: 'GET or HEAD only' });
      }
      const url = new URL(request.url, `http://${HOST}`);
      if (url.pathname === '/v1/device/update') {
        if (!PLATFORMS.includes(url.searchParams.get('platform'))) {
          return sendJson(response, 400, { error: 'platform must be android or ios' });
        }
        // The app downloads from the address it asked, which its cleartext rules already allow.
        const origin = `http://${LOOPBACK.test(host) ? host : `${HOST}:${request.socket.localPort}`}`;
        return sendJson(response, 200, answerCheck(root, url.searchParams, origin));
      }
      const wanted = PACKAGE_PATH.exec(url.pathname);
      if (wanted) return sendPackage(root, request, response, wanted[1], wanted[2]);
      return sendJson(response, 404, { error: 'not found' });
    } catch (error) {
      log(`error: ${error.stack}`);
      return sendJson(response, 500, { error: 'server error' });
    }
  });
}

export function listen(server, port) {
  return new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(port, HOST, () => resolve(server.address()));
  });
}
