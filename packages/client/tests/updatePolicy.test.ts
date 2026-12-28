import { describe, expect, it } from 'vitest';

import type { InstallMode } from '../src/api/types.ts';
import { applyAt, type ApplyAt } from '../src/policy/UpdatePolicy.ts';

const SERVER_MODES: readonly InstallMode[] = ['IMMEDIATE', 'ON_NEXT_RESTART', 'ON_NEXT_RESUME'];

type Row = [InstallMode | undefined, boolean | undefined, ApplyAt, ApplyAt, ApplyAt];

// The app's installMode and applyNow, then the answer for each server mode in the order above.
const OPTIONAL: Row[] = [
  [undefined, undefined, 'now', 'nextStart', 'resume'],
  [undefined, false, 'now', 'nextStart', 'resume'],
  [undefined, true, 'now', 'now', 'now'],
  ['IMMEDIATE', undefined, 'now', 'now', 'now'],
  ['IMMEDIATE', false, 'now', 'now', 'now'],
  ['IMMEDIATE', true, 'now', 'now', 'now'],
  ['ON_NEXT_RESTART', undefined, 'nextStart', 'nextStart', 'nextStart'],
  ['ON_NEXT_RESTART', false, 'nextStart', 'nextStart', 'nextStart'],
  ['ON_NEXT_RESTART', true, 'nextStart', 'nextStart', 'nextStart'],
  ['ON_NEXT_RESUME', undefined, 'resume', 'resume', 'resume'],
  ['ON_NEXT_RESUME', false, 'resume', 'resume', 'resume'],
  ['ON_NEXT_RESUME', true, 'resume', 'resume', 'resume'],
];

describe('when a staged release starts', () => {
  it.each(OPTIONAL)('installMode %s, applyNow %s', (installMode, applyNow, ...expected) => {
    const actual = SERVER_MODES.map((serverMode) =>
      applyAt({ mandatory: false, serverMode, installMode, applyNow }),
    );
    expect(actual).toEqual(expected);
  });

  it.each(OPTIONAL)('never by itself when required: %s, %s', (installMode, applyNow) => {
    for (const serverMode of SERVER_MODES) {
      expect(applyAt({ mandatory: true, serverMode, installMode, applyNow })).toBe('nextStart');
    }
  });
});
