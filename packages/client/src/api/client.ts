import type { ReleaseOffer } from '@rnota/protocol';

import type { NativeInstallProgress, NativeInstallResult, Spec } from '../native/NativeRNOta.ts';
import { parseCheckResponse } from './checkResponse.ts';
import {
  INSTALL_CODES,
  INSTALL_PHASES,
  type CheckResult,
  type CurrentRelease,
  type InstallOptions,
  type InstallProgress,
  type InstallResult,
  type OtaConfig,
  type SyncOptions,
  type SyncResult,
} from './types.ts';

const CHECK_TIMEOUT_MILLIS = 30_000;

export type FetchLike = (
  url: string,
  init: { headers: Record<string, string>; signal: AbortSignal },
) => Promise<{ readonly ok: boolean; readonly status: number; text(): Promise<string> }>;

export interface ClientDependencies {
  /** Null when the app was built without the native module. */
  readonly native: Spec | null;
  readonly platform: string;
  readonly fetch: FetchLike;
}

export interface OtaClient {
  configure(config: OtaConfig): void;
  /** Never rejects for the server or the network. Calls made meanwhile share the request. */
  checkForUpdate(): Promise<CheckResult>;
  /** Stages the release for the next launch. Resolves with a code whatever happens natively. */
  install(release: ReleaseOffer, options?: InstallOptions): Promise<InstallResult>;
  /**
   * Checks, downloads, verifies and stages in one call. Never rejects for the server, the network
   * or the release. It confirms the running release first, so call it after the first screen has
   * rendered, or pass `notifyAppReady: false`. Calls made meanwhile share one run, with the
   * `onProgress` and `signal` of the call that started it.
   */
  sync(options?: SyncOptions): Promise<SyncResult>;
  /**
   * Confirms that the running release works. Call it after the first screen has rendered: a
   * release that never confirms is rolled back. False when there is nothing to confirm.
   */
  notifyAppReady(): Promise<boolean>;
  /**
   * Reloads JavaScript now, so that a staged release or a retreat runs without restarting the app.
   * False when there is nothing to apply, or the app is not wired for it. The calling code stops
   * soon after true.
   */
  applyUpdate(): Promise<boolean>;
  /** Takes effect at the next launch. */
  rollbackToEmbedded(): Promise<boolean>;
  /** Takes effect at the next launch. */
  rollbackToPrevious(): Promise<boolean>;
  /** Null when OTA is off in this app. */
  getCurrentRelease(): Promise<CurrentRelease | null>;
}

function toResult(native: NativeInstallResult): InstallResult {
  const code = INSTALL_CODES.find((known) => known === native.code) ?? 'UNKNOWN';
  const detail = code === 'UNKNOWN' ? native.code : native.detail;
  return {
    code,
    ok: code === 'STAGED' || code === 'ALREADY_PENDING' || code === 'ALREADY_ACTIVE',
    ...(native.httpStatus == null ? {} : { httpStatus: native.httpStatus }),
    ...(detail == null ? {} : { detail }),
  };
}

function toProgress(native: NativeInstallProgress): InstallProgress | null {
  const phase = INSTALL_PHASES.find((known) => known === native.phase);
  if (phase === undefined) return null;
  return {
    releaseId: native.releaseId,
    phase,
    ...(native.receivedBytes == null ? {} : { receivedBytes: native.receivedBytes }),
    ...(native.totalBytes == null ? {} : { totalBytes: native.totalBytes }),
  };
}

export function createOtaClient({ native, platform, fetch }: ClientDependencies): OtaClient {
  let config: OtaConfig | null = null;
  let checking: Promise<CheckResult> | null = null;
  let syncing: Promise<SyncResult> | null = null;
  let applying: Promise<boolean> | null = null;
  let installs = 0;

  async function check(server: OtaConfig): Promise<CheckResult> {
    const current = (await native?.getCurrentRelease()) ?? null;
    if (current === null) return { action: 'none', failure: 'NOT_CONFIGURED' };

    const query = Object.entries({
      app_id: server.appId,
      channel: server.channel,
      platform,
      runtime_version: current.runtimeVersion,
      binary_version: current.binaryVersion,
      current_release: current.running ?? 'embedded',
    })
      .map(([name, value]) => `${name}=${encodeURIComponent(value)}`)
      .join('&');
    const url = `${server.serverUrl.replace(/\/+$/, '')}/v1/device/update?${query}`;

    const timeout = new AbortController();
    const timer = setTimeout(() => timeout.abort(), CHECK_TIMEOUT_MILLIS);
    try {
      const response = await fetch(url, {
        headers: { accept: 'application/json' },
        signal: timeout.signal,
      });
      if (!response.ok) return { action: 'none', failure: 'HTTP_STATUS' };
      return parseCheckResponse(await response.text());
    } catch {
      return { action: 'none', failure: 'NETWORK' };
    } finally {
      clearTimeout(timer);
    }
  }

  async function checkAndStage(options: InstallOptions): Promise<SyncResult> {
    const found = await ota.checkForUpdate();
    if (found.action === 'rollback') {
      return { status: 'rollbackRequested', toRelease: found.toRelease };
    }
    if (found.action === 'none') {
      return found.failure === undefined
        ? { status: 'upToDate' }
        : { status: 'checkFailed', failure: found.failure };
    }
    const { id: releaseId, mandatory } = found.release;
    const result = await ota.install(found.release, options);
    if (result.code === 'ALREADY_ACTIVE') return { status: 'upToDate' };
    return result.ok
      ? { status: 'staged', releaseId, applying: false, mandatory }
      : { status: 'installFailed', releaseId, result };
  }

  const ota: OtaClient = {
    configure(next) {
      config = next;
      checking = null;
      syncing = null;
    },

    sync({ notifyAppReady = true, applyNow = false, ...options } = {}) {
      if (config === null) {
        return Promise.reject(new Error('Call OtaClient.configure() before sync()'));
      }
      // Each call confirms for itself: the one that started the run may have declined to.
      const confirming = notifyAppReady
        ? ota.notifyAppReady().then(
            () => undefined,
            (error: unknown) => String(error),
          )
        : Promise.resolve(undefined);
      if (syncing === null) {
        const run: Promise<SyncResult> = confirming
          .then(() => checkAndStage(options))
          .catch((error: unknown): SyncResult => ({ status: 'failed', detail: String(error) }))
          .finally(() => {
            if (syncing === run) syncing = null;
          });
        syncing = run;
      }
      const shared = syncing;
      return confirming.then(async (confirmError) => {
        let result = await shared;
        if (applyNow && result.status === 'staged') {
          // A reload that cannot be made leaves the release staged for the next launch.
          result = { ...result, applying: await ota.applyUpdate().catch(() => false) };
        }
        return { ...result, ...(confirmError === undefined ? {} : { confirmError }) };
      });
    },

    checkForUpdate() {
      if (config === null) {
        return Promise.reject(new Error('Call OtaClient.configure() before checkForUpdate()'));
      }
      if (checking === null) {
        const request = check(config).finally(() => {
          if (checking === request) checking = null;
        });
        checking = request;
      }
      return checking;
    },

    async install(release, { onProgress, signal } = {}) {
      if (signal?.aborted) return { code: 'CANCELLED', ok: false };
      if (native === null) return { code: 'NOT_CONFIGURED', ok: false };

      // Unique across JavaScript reloads: an earlier instance's install may still be running.
      installs += 1;
      const requestId = `${Date.now()}-${installs}-${Math.random().toString(36).slice(2)}`;
      const subscription = onProgress
        ? native.onInstallProgress((event) => {
            const progress = event.requestId === requestId ? toProgress(event) : null;
            if (progress) onProgress(progress);
          })
        : undefined;
      const cancel = () => native.cancelInstall(requestId);
      try {
        // Native calls run in the order made, so the cancel cannot overtake the install.
        const running = native.install(
          {
            releaseId: release.id,
            manifest: release.manifest,
            signature: release.signature,
            packageUrl: release.package.url,
          },
          requestId,
        );
        signal?.addEventListener('abort', cancel);
        return toResult(await running);
      } finally {
        signal?.removeEventListener('abort', cancel);
        subscription?.remove();
      }
    },

    async notifyAppReady() {
      return native ? native.notifyAppReady() : false;
    },

    applyUpdate() {
      // A native half older than this JavaScript has no such method.
      if (typeof native?.applyUpdate !== 'function') return Promise.resolve(false);
      // One reload answers every caller, since it ends them all.
      if (applying === null) {
        applying = native.applyUpdate().then(
          (reloading) => {
            if (!reloading) applying = null;
            return reloading;
          },
          (error: unknown) => {
            applying = null;
            throw error;
          },
        );
      }
      return applying;
    },

    async rollbackToEmbedded() {
      return native ? native.rollbackToEmbedded() : false;
    },

    async rollbackToPrevious() {
      return native ? native.rollbackToPrevious() : false;
    },

    async getCurrentRelease() {
      return (await native?.getCurrentRelease()) ?? null;
    },
  };
  return ota;
}
