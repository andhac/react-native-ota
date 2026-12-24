// The development signing key: node server/keys.mjs [--force]
//
// Writes .dev-keys/private-key.pem and .dev-keys/public-key.hex, which git ignores. The app build
// reads the public half from there.

import { createPrivateKey, createPublicKey, generateKeyPairSync } from 'node:crypto';
import { chmodSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import path from 'node:path';

import { isMain, keysDirectory } from './paths.mjs';

// RFC 8032 section 7.1 test 1, which the fixtures are signed with. Its private half is public.
const PUBLISHED_TEST_KEY = 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a';

/** The raw 32 bytes of an Ed25519 public key, as the 64 hex digits the app is configured with. */
export function publicKeyHex(key) {
  return createPublicKey(key).export({ format: 'der', type: 'spki' }).subarray(-32).toString('hex');
}

export function createKeys(directory, { force = false } = {}) {
  const privateFile = path.join(directory, 'private-key.pem');
  const publicFile = path.join(directory, 'public-key.hex');
  const existing = [privateFile, publicFile].filter((file) => existsSync(file));
  if (existing.length > 0 && !force) {
    throw new Error(
      `${existing.join(' and ')} already there. An installed app trusts that key: ` +
        'pass --force to replace it, then rebuild the app.',
    );
  }
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  for (const file of existing) rmSync(file);

  const { privateKey } = generateKeyPairSync('ed25519');
  const pem = privateKey.export({ format: 'pem', type: 'pkcs8' });
  writeFileSync(privateFile, pem, { mode: 0o600, flag: 'wx' });
  chmodSync(privateFile, 0o600);
  const hex = publicKeyHex(privateKey);
  writeFileSync(publicFile, `${hex}\n`, { flag: 'wx' });
  return hex;
}

export function loadPrivateKey(directory) {
  const file = path.join(directory, 'private-key.pem');
  if (!existsSync(file)) throw new Error(`no signing key: run npm run ota:keys first (${file})`);
  const key = createPrivateKey(readFileSync(file));
  if (key.asymmetricKeyType !== 'ed25519') throw new Error(`${file} is not an Ed25519 key`);
  if (publicKeyHex(key) === PUBLISHED_TEST_KEY) {
    throw new Error(`${file} is the published RFC 8032 test key, which no app may trust`);
  }
  // The app is built with public-key.hex: releases signed with another key would all be refused.
  const publicFile = path.join(directory, 'public-key.hex');
  if (existsSync(publicFile) && readFileSync(publicFile, 'utf8').trim() !== publicKeyHex(key)) {
    throw new Error(`${publicFile} is not the public half of ${file}`);
  }
  return key;
}

if (isMain(import.meta.url)) {
  const hex = createKeys(keysDirectory, { force: process.argv.includes('--force') });
  console.log(`Public key ${hex}\nRebuild the app so that it trusts this key.`);
}
