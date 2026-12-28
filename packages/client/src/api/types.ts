import type { ReleaseOffer } from '@rnota/protocol';

export interface OtaConfig {
  /** Not a trust boundary: only signed, newer releases install, whatever the server is. */
  readonly serverUrl: string;
  readonly appId: string;
  readonly channel: string;
  /**
   * Turns anonymous usage reports on and says where they go: https, or http to this machine. Left
   * out, nothing is collected, and whatever an earlier start collected is deleted.
   */
  readonly reports?: { readonly url: string };
}

/** Why a check found nothing to act on, when the reason is not that the app is up to date. */
export type CheckFailure = 'NOT_CONFIGURED' | 'NETWORK' | 'HTTP_STATUS' | 'MALFORMED_RESPONSE';

export type CheckResult =
  | { readonly action: 'none'; readonly failure?: CheckFailure }
  | { readonly action: 'update'; readonly release: ReleaseOffer }
  /** The server asks for a retreat. Nothing applies it: the app decides. */
  | { readonly action: 'rollback'; readonly toRelease: string };

/** The same names as `InstallCode` on both platforms. */
export const INSTALL_CODES = [
  'STAGED',
  'ALREADY_PENDING',
  'ALREADY_ACTIVE',
  'INSTALL_IN_PROGRESS',
  'CANCELLED',
  'NOT_CONFIGURED',
  'INVALID_RELEASE',
  'SIGNATURE_INVALID',
  'INCOMPATIBLE_RUNTIME',
  'STALE_RELEASE',
  'ROLLED_BACK_RELEASE',
  'RELEASE_IN_USE',
  'ROLLBACK_PENDING',
  'TOO_LARGE',
  'INSUFFICIENT_SPACE',
  'INSECURE_URL',
  'NETWORK',
  'PACKAGE_MISMATCH',
  'PACKAGE_INVALID',
  'STORAGE_ERROR',
] as const;

/** `UNKNOWN` is a code from a newer native half than this JavaScript. */
export type InstallCode = (typeof INSTALL_CODES)[number] | 'UNKNOWN';

export interface InstallResult {
  readonly code: InstallCode;
  /** The release is verified and active, or will be at the next launch. */
  readonly ok: boolean;
  readonly httpStatus?: number;
  /** For logs; not stable. */
  readonly detail?: string;
}

export const INSTALL_PHASES = ['DOWNLOADING', 'VERIFYING', 'STAGING'] as const;

export type InstallPhase = (typeof INSTALL_PHASES)[number];

/** Byte counts are set only while downloading. They can start above zero and can go back. */
export interface InstallProgress {
  readonly releaseId: string;
  readonly phase: InstallPhase;
  readonly receivedBytes?: number;
  readonly totalBytes?: number;
}

/** The part of `AbortSignal` that is used here. */
export interface CancelSignal {
  readonly aborted: boolean;
  addEventListener(type: 'abort', listener: () => void): void;
  removeEventListener(type: 'abort', listener: () => void): void;
}

export interface InstallOptions {
  readonly onProgress?: (progress: InstallProgress) => void;
  /** Aborting has no effect once the release is being staged. */
  readonly signal?: CancelSignal;
}

/**
 * When a staged release starts: at once, when the app comes back from the background, or at the next
 * start.
 */
export type InstallMode = ReleaseOffer['install_mode'];

export interface SyncOptions extends InstallOptions {
  /** Confirm the running release before anything else. Default true. */
  readonly notifyAppReady?: boolean;
  /** Used instead of the release's `install_mode`. A required release ignores it. */
  readonly installMode?: InstallMode;
  /** Reload JavaScript at once, like `installMode: 'IMMEDIATE'`. `installMode` comes first. */
  readonly applyNow?: boolean;
  /** For `ON_NEXT_RESUME`: how long the app must have been in the background. Default 300. */
  readonly minimumBackgroundSeconds?: number;
}

export type SyncResult = {
  /** Confirming the running release failed. The rest of the sync went ahead. */
  readonly confirmError?: string;
} & (
  | { readonly status: 'upToDate' }
  /**
   * Verified and staged. With `applying`, JavaScript is about to reload into it; otherwise it
   * runs at the next launch. With `mandatory`, the server marks the release as required: show the
   * user that they have to update, and call `applyUpdate` when they agree.
   */
  | {
      readonly status: 'staged';
      readonly releaseId: string;
      readonly applying: boolean;
      readonly mandatory: boolean;
    }
  /** The server asks for a retreat. Nothing applies it: the app decides. */
  | { readonly status: 'rollbackRequested'; readonly toRelease: string }
  | { readonly status: 'checkFailed'; readonly failure: CheckFailure }
  | { readonly status: 'installFailed'; readonly releaseId: string; readonly result: InstallResult }
  /** The native module itself failed. */
  | { readonly status: 'failed'; readonly detail: string }
);

export interface CurrentRelease {
  /** The release this process is running; null for the bundle in the app. */
  readonly running: string | null;
  /** A verified release waiting for the next launch. */
  readonly pending: string | null;
  readonly runtimeVersion: string;
  readonly binaryVersion: string;
}
