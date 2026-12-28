/** When a release that `sync()` staged starts to run (M7). It decides and does nothing else. */
import type { InstallMode } from '../api/types.ts';

/** `nextStart`: the library does not reload for this release. */
export type ApplyAt = 'now' | 'resume' | 'nextStart';

export interface PolicyInput {
  /** The server marks the release as required. */
  readonly mandatory: boolean;
  /** The release's `install_mode`. */
  readonly serverMode: InstallMode;
  /** These two are the app's `sync()` options, and come before the server. */
  readonly installMode?: InstallMode | undefined;
  readonly applyNow?: boolean | undefined;
}

const APPLY_AT: Record<InstallMode, ApplyAt> = {
  IMMEDIATE: 'now',
  ON_NEXT_RESUME: 'resume',
  ON_NEXT_RESTART: 'nextStart',
};

export function applyAt({ mandatory, serverMode, installMode, applyNow }: PolicyInput): ApplyAt {
  // A required release waits for the app, which shows its own screen and calls applyUpdate().
  if (mandatory) return 'nextStart';
  return APPLY_AT[installMode ?? (applyNow ? 'IMMEDIATE' : serverMode)];
}
