// Signs signed-slot/manifest.json after an edit: node packages/protocol/fixtures/sign-slot.mjs
//
// The key is RFC 8032 section 7.1 test 1. Its private half is public: never trust it in an app.
// The slot has no package, so package.size and package.sha256 are placeholders.
import { createHash, createPrivateKey, createPublicKey, sign } from 'node:crypto';
import { readFileSync, writeFileSync } from 'node:fs';

const SEED = '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60';
const PKCS8_PREFIX = '302e020100300506032b657004220420';

const slot = new URL('signed-slot/', import.meta.url);
const manifest = JSON.parse(readFileSync(new URL('manifest.json', slot), 'utf8'));

for (const { path, size, sha256 } of [{ ...manifest.bundle, path: manifest.bundle.file }, ...manifest.assets]) {
  const bytes = readFileSync(new URL(path, slot));
  if (bytes.length !== size || createHash('sha256').update(bytes).digest('hex') !== sha256) {
    throw new Error(`${path} does not match the manifest`);
  }
}

// Canonical form (BUNDLE_VERIFIER.md). Safe for this manifest: its only numbers are small integers.
const canonical = (value) => {
  if (Array.isArray(value)) return `[${value.map(canonical).join(',')}]`;
  if (value === null || typeof value !== 'object') return JSON.stringify(value);
  const keys = Object.keys(value).sort((a, b) => Buffer.compare(Buffer.from(a), Buffer.from(b)));
  return `{${keys.map((key) => `${JSON.stringify(key)}:${canonical(value[key])}`).join(',')}}`;
};

const key = createPrivateKey({ key: Buffer.from(PKCS8_PREFIX + SEED, 'hex'), format: 'der', type: 'pkcs8' });
const publicKey = createPublicKey(key).export({ format: 'der', type: 'spki' }).subarray(-32);
const signature = sign(null, Buffer.from(canonical(manifest)), key);

writeFileSync(new URL('manifest.json.sig', slot), `${signature.toString('base64')}\n`);
writeFileSync(new URL('public-key.hex', slot), `${publicKey.toString('hex')}\n`);
