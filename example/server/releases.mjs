// The release folder. One release is <root>/<platform>/<runtime version>/<release id>/, and it
// appears there complete or not at all.

import { createHash, sign } from 'node:crypto';
import {
  existsSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from 'node:fs';
import path from 'node:path';

import { canonicalize } from './canonical.mjs';
import { writeZip } from './zip.mjs';

export const PLATFORMS = ['android', 'ios'];
export const BUNDLE_FILE = 'bundle.hbc';
/** The rule for release ids, used for every name that becomes a folder. */
const NAME = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;
const ASSET = /^(assets\/.+|raw\/[^/]+|drawable-(ldpi|[mh]dpi|x{1,3}hdpi|[1-9][0-9]*dpi)\/[^/]+)$/;

/** What the server offers, until `offer.json` says otherwise. */
export const DEFAULT_OFFER = {
  offer: 'latest',
  badSignature: false,
  bytesPerSecond: 0,
  mandatory: false,
  installMode: 'ON_NEXT_RESTART',
};

const sha256 = (bytes) => createHash('sha256').update(bytes).digest('hex');

/** Replaces the file in one step, so an interrupted write leaves the old content. */
function writeJson(file, value) {
  mkdirSync(path.dirname(file), { recursive: true });
  writeFileSync(`${file}.tmp`, `${JSON.stringify(value, null, 2)}\n`);
  renameSync(`${file}.tmp`, file);
}

function readJson(file, fallback) {
  return existsSync(file) ? JSON.parse(readFileSync(file, 'utf8')) : fallback;
}

function folders(directory) {
  if (!existsSync(directory)) return [];
  return readdirSync(directory, { withFileTypes: true })
    .filter((entry) => entry.isDirectory() && NAME.test(entry.name))
    .map((entry) => entry.name);
}

/** Every release of a platform, oldest first. */
export function listReleases(root, platform) {
  const found = [];
  const base = path.join(root, platform);
  for (const runtimeVersion of folders(base)) {
    for (const id of folders(path.join(base, runtimeVersion))) {
      const directory = path.join(base, runtimeVersion, id);
      const release = readJson(path.join(directory, 'release.json'), null);
      if (release) found.push({ ...release, directory });
    }
  }
  return found.sort((a, b) => a.sequence - b.sequence);
}

/** v2, v3, …: v1 is the bundle inside the app. */
export function nextLabel(root, platform, runtimeVersion) {
  const numbers = listReleases(root, platform)
    .filter((release) => release.runtimeVersion === runtimeVersion)
    .map((release) => Number(/^v([0-9]+)$/.exec(release.label)?.[1] ?? 1));
  return `v${Math.max(1, ...numbers) + 1}`;
}

/**
 * Higher than every earlier one. The clock keeps it rising after the release folder has been
 * deleted, so an app that installed a release before still takes the next.
 */
function takeSequence(root, now) {
  const file = path.join(root, 'sequence.json');
  const last = readJson(file, { last: 0 }).last;
  const sequence = Math.max(last + 1, Math.floor(now / 1000));
  writeJson(file, { last: sequence });
  return sequence;
}

/**
 * Packages, signs and stores one release. `files` is a `Map` of package path to `Buffer`: the
 * Hermes bundle as `bundle.hbc`, and the assets.
 */
export function createRelease({
  root,
  platform,
  runtimeVersion,
  label,
  files,
  privateKey,
  now = Date.now(),
}) {
  if (!PLATFORMS.includes(platform)) throw new Error(`unknown platform ${platform}`);
  for (const [what, value] of Object.entries({ runtimeVersion, label })) {
    if (!NAME.test(value)) throw new Error(`${what} ${JSON.stringify(value)} is not a usable name`);
  }
  if (!files.has(BUNDLE_FILE)) throw new Error(`no ${BUNDLE_FILE}`);
  for (const [name, data] of files) {
    if (name !== BUNDLE_FILE && !ASSET.test(name)) {
      throw new Error(`${name} is not in assets/, raw/ or drawable-<density>/`);
    }
    if (data.length === 0) throw new Error(`${name} is empty, which a manifest cannot list`);
  }

  const sequence = takeSequence(root, now);
  const id = `${label}-${platform}-${sequence}`;
  if (!NAME.test(id)) throw new Error(`release id ${id} is too long`);

  const archive = writeZip(files);
  const describe = (data) => ({ sha256: sha256(data), size: data.length });
  const manifest = JSON.stringify(
    {
      schemaVersion: 1,
      releaseId: id,
      sequence,
      runtimeVersion,
      package: describe(archive),
      bundle: { file: BUNDLE_FILE, ...describe(files.get(BUNDLE_FILE)) },
      assets: [...files.keys()]
        .filter((name) => name !== BUNDLE_FILE)
        .sort()
        .map((name) => ({ path: name, ...describe(files.get(name)) })),
    },
    null,
    2,
  );
  const signature = sign(null, Buffer.from(canonicalize(manifest)), privateKey).toString('base64');

  const directory = path.join(root, platform, runtimeVersion, id);
  const partial = path.join(root, platform, runtimeVersion, `.partial-${id}`);
  rmSync(partial, { recursive: true, force: true });
  mkdirSync(partial, { recursive: true });
  writeFileSync(path.join(partial, 'package.zip'), archive);
  writeFileSync(path.join(partial, 'manifest.json'), manifest);
  writeFileSync(path.join(partial, 'manifest.json.sig'), `${signature}\n`);
  const release = { id, label, platform, runtimeVersion, sequence };
  writeJson(path.join(partial, 'release.json'), release);
  renameSync(partial, directory);
  return { ...release, directory };
}

export function readOffer(root) {
  return { ...DEFAULT_OFFER, ...readJson(path.join(root, 'offer.json'), {}) };
}

export function writeOffer(root, offer) {
  writeJson(path.join(root, 'offer.json'), { ...DEFAULT_OFFER, ...offer });
}
