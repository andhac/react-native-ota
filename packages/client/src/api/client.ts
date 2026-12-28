import type { ReleaseOffer } from '@rnota/protocol';

import type { NativeInstallProgress, NativeInstallResult, Spec } from '../native/NativeRNOta.ts';
import { applyAt } from '../policy/UpdatePolicy.ts';
import { createReporter, isReportUrl, type Reporter } from '../telemetry/TelemetryClient.ts';
import { parseCheckResponse } from './checkResponse.ts';
import {
  INSTALL_CODES,
  INSTALL_PHASES,
  type CheckResult,
  type CurrentRelease,
  type InstallMode,
  type InstallOptions,
  type InstallProgress,
  type InstallResult,
  type OtaConfig,
  type SyncOptions,
  type SyncResult,
} from './types.ts';

const CHECK_TIMEOUT_MILLIS = 30_000;
const DEFAULT_MINIMUM_BACKGROUND_SECONDS = 300;

export type FetchLike = (
  url: string,
  init: {
    headers: Record<string, string>;
    signal: AbortSignal;
    method?: 'POST';
    body?: string;
  },
) => Promise<{ readonly ok: boolean; readonly status: number; text(): Promise<string> }>;

export interface ClientDependencies {
  /** Null when the app was built without the native module. */
  readonly native: Spec | null;
  readonly platform: string;
  readonly fetch: FetchLike;
  /** React Native's `AppState`, for releases that start on resume. */
  readonly appState: AppStateSource;
}

export interface AppStateSource {
  addEventListener(type: 'change', listener: (state: string) => void): unknown;
}

/** What one run found, with the server's wish for the release it staged. */
interface SyncRun {
  readonly result: SyncResult;
  readonly serverMode?: InstallMode;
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
   * False when there is nothing to apply, the app is not wired for it, or a critical section is
   * open. The calling code stops soon after true.
   */
  applyUpdate(): Promise<boolean>;
  /**
   * Keeps the library from reloading until the returned function is called, for work that must not
   * be cut off. Sections can overlap. It does not stop a restart of the app.
   */
  markCriticalSection(): () => void;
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

export function createOtaClient({
  native,
  platform,
  fetch,
  appState,
}: ClientDependencies): OtaClient {
  let config: OtaConfig | null = null;
  let checking: Promise<CheckResult> | null = null;
  let syncing: Promise<SyncRun> | null = null;
  let applying: Promise<boolean> | null = null;
  let installs = 0;
  let criticalSections = 0;
  // The reload still owed to a release that sync() staged.
  let waiting: { until: 'sectionsEnd' } | { until: 'resume'; millis: number } | null = null;
  let watching = false;
  let backgroundedAt: number | null = null;
  // Null while usage reports are off.
  let reporter: Reporter | null = null;
  let retreated = false;

  function retreating(): void {
    // The staged release is being dropped: a later reload would be for the retreat instead, and
    // its going away is not a rollback by the library.
    waiting = null;
    retreated = true;
    reporter?.retreatRequested();
  }

  /** `configure` is the only switch: without `reports` they are off, and what was kept is deleted. */
  function switchReports({ reports, appId, channel }: OtaConfig): void {
    if (reports !== undefined && !isReportUrl(reports.url)) {
      console.warn('react-native-ota: reports.url must be https; usage reports are off');
    } else if (reports !== undefined) {
      const target = { url: reports.url, appId, channel };
      if (reporter !== null) reporter.retarget(target);
      // A native half older than this JavaScript cannot keep them.
      else if (typeof native?.readReports === 'function') {
        reporter = createReporter({ native, fetch, platform }, target, retreated);
      }
      return;
    }
    reporter?.close();
    reporter = null;
    if (typeof native?.writeReports === 'function') {
      void native.writeReports(null).catch(() => false);
    }
  }

  function reloadStaged(): Promise<boolean> {
    waiting = null;
    // A reload that cannot be made leaves the release staged for the next launch.
    return ota.applyUpdate().catch(() => false);
  }

  /** From the first sync() on, so that a release staged in the background counts that time. */
  function watchAppState(): void {
    if (watching) return;
    watching = true;
    appState.addEventListener('change', (state) => {
      if (state === 'background') {
        backgroundedAt = Date.now();
        return;
      }
      if (state !== 'active') return;
      const since = backgroundedAt;
      backgroundedAt = null;
      if (waiting?.until !== 'resume' || since === null || criticalSections > 0) return;
      if (Date.now() - since >= waiting.millis) void reloadStaged();
    });
  }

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
      const found = parseCheckResponse(await response.text());
      if (found.action === 'update') reporter?.offered(found.release.id);
      return found;
    } catch {
      return { action: 'none', failure: 'NETWORK' };
    } finally {
      clearTimeout(timer);
    }
  }

  async function checkAndStage(options: InstallOptions): Promise<SyncRun> {
    const found = await ota.checkForUpdate();
    if (found.action === 'rollback') {
      return { result: { status: 'rollbackRequested', toRelease: found.toRelease } };
    }
    if (found.action === 'none') {
      return {
        result:
          found.failure === undefined
            ? { status: 'upToDate' }
            : { status: 'checkFailed', failure: found.failure },
      };
    }
    const { id: releaseId, mandatory, install_mode: serverMode } = found.release;
    const result = await ota.install(found.release, options);
    if (result.code === 'ALREADY_ACTIVE') return { result: { status: 'upToDate' } };
    if (!result.ok) return { result: { status: 'installFailed', releaseId, result } };
    // What was decided for this or an earlier release no longer holds: each call decides again.
    waiting = null;
    return { result: { status: 'staged', releaseId, applying: false, mandatory }, serverMode };
  }

  const ota: OtaClient = {
    configure(next) {
      config = next;
      checking = null;
      syncing = null;
      switchReports(next);
    },

    sync({
      notifyAppReady = true,
      applyNow,
      installMode,
      minimumBackgroundSeconds = DEFAULT_MINIMUM_BACKGROUND_SECONDS,
      ...options
    } = {}) {
      if (config === null) {
        return Promise.reject(new Error('Call OtaClient.configure() before sync()'));
      }
      watchAppState();
      // Each call confirms for itself: the one that started the run may have declined to.
      const confirming = notifyAppReady
        ? ota.notifyAppReady().then(
            () => undefined,
            (error: unknown) => String(error),
          )
        : Promise.resolve(undefined);
      if (syncing === null) {
        const run: Promise<SyncRun> = confirming
          .then(() => checkAndStage(options))
          .catch((error: unknown): SyncRun => ({
            result: { status: 'failed', detail: String(error) },
          }))
          .finally(() => {
            if (syncing === run) syncing = null;
          });
        syncing = run;
      }
      const shared = syncing;
      return confirming.then(async (confirmError) => {
        const { serverMode, ...run } = await shared;
        let { result } = run;
        if (result.status === 'staged' && serverMode !== undefined) {
          const { mandatory } = result;
          const at = applyAt({ mandatory, serverMode, installMode, applyNow });
          if (at === 'now') {
            if (criticalSections > 0 && applying === null) waiting = { until: 'sectionsEnd' };
            else result = { ...result, applying: await reloadStaged() };
          } else if (at === 'resume') {
            // A call that wants the release now keeps that.
            waiting ??= { until: 'resume', millis: minimumBackgroundSeconds * 1000 };
          }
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
      const reporting = reporter;
      const subscription =
        onProgress || reporting
          ? native.onInstallProgress((event) => {
              const progress = event.requestId === requestId ? toProgress(event) : null;
              if (!progress) return;
              if (progress.phase === 'DOWNLOADING') reporting?.downloadStarted(release.id);
              if (progress.phase === 'VERIFYING') reporting?.downloaded(release.id);
              onProgress?.(progress);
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
        const result = toResult(await running);
        // Another release took the staged one's place, and nothing has decided when it starts.
        if (result.code === 'STAGED') waiting = null;
        // Recorded before the answer, and so before any reload it leads to.
        reporting?.installed(release.id, result.code);
        return result;
      } finally {
        signal?.removeEventListener('abort', cancel);
        subscription?.remove();
      }
    },

    async notifyAppReady() {
      const confirmed = native ? await native.notifyAppReady() : false;
      if (confirmed) reporter?.confirmed();
      return confirmed;
    },

    applyUpdate() {
      // A native half older than this JavaScript has no such method.
      if (typeof native?.applyUpdate !== 'function') return Promise.resolve(false);
      // One reload answers every caller, since it ends them all.
      if (applying === null) {
        if (criticalSections > 0) return Promise.resolve(false);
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

    markCriticalSection() {
      criticalSections += 1;
      let open = true;
      return () => {
        if (!open) return;
        open = false;
        criticalSections -= 1;
        if (criticalSections === 0 && waiting?.until === 'sectionsEnd') void reloadStaged();
      };
    },

    async rollbackToEmbedded() {
      retreating();
      return native ? native.rollbackToEmbedded() : false;
    },

    async rollbackToPrevious() {
      retreating();
      return native ? native.rollbackToPrevious() : false;
    },

    async getCurrentRelease() {
      return (await native?.getCurrentRelease()) ?? null;
    },
  };
  return ota;
}
