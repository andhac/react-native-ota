// The devices run the same vectors: packages/protocol/fixtures/canonical-json.

import { readdirSync, readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';

import { canonicalize } from './canonical.mjs';

const fixtures = new URL('../../packages/protocol/fixtures/', import.meta.url);
const read = (name) => readFileSync(new URL(name, fixtures));
const names = (folder) => readdirSync(new URL(folder, fixtures)).sort();

const valid = names('canonical-json/valid/')
  .filter((name) => name.endsWith('.input.json'))
  .map((name) => name.replace('.input.json', ''));
const invalid = names('canonical-json/invalid/');

describe('canonicalize', () => {
  it('has the vectors to run', () => {
    expect(valid.length).toBeGreaterThan(10);
    expect(invalid.length).toBeGreaterThan(50);
  });

  it.each(valid)('writes %s as the devices do', (name) => {
    const canonical = canonicalize(read(`canonical-json/valid/${name}.input.json`));
    expect(Buffer.from(canonical)).toEqual(read(`canonical-json/valid/${name}.canonical.json`));
  });

  it.each(invalid)('refuses %s', (name) => {
    expect(() => canonicalize(read(`canonical-json/invalid/${name}`))).toThrow();
  });
});
