/**
 * Anonymous usage reports (M8). It exists only while the app has them on. Nothing here may delay or
 * fail an update call: every method returns at once and no failure gets out.
 */
import type { ReportBatch, ReportEventType } from '@rnota/protocol';

import type { FetchLike } from '../api/client.ts';
import type { InstallCode } from '../api/types.ts';
import type { NativeCurrentRelease, Spec } from '../native/NativeRNOta.ts';
import type { QueuedBatch } from './eventTypes.ts';
import { addEvent, freshState, nextBatch, parseState, type ReportState } from './reportState.ts';

const SEND_TIMEOUT_MILLIS = 30_000;

const VERIFY_FAILURES: readonly InstallCode[] = [
  'SIGNATURE_INVALID',
  'INVALID_RELEASE',
  'INCOMPATIBLE_RUNTIME',
  'PACKAGE_MISMATCH',
  'PACKAGE_INVALID',
];

export interface ReportTarget {
  readonly url: string;
  readonly appId: string;
  readonly channel: string;
}

/** https, or plain http to this machine for testing. */
export function isReportUrl(url: string): boolean {
  return (
    /^https:\/\/[^\s/?#]/i.test(url) ||
    /^http:\/\/(localhost|127\.0\.0\.1)(:\d+)?([/?#]|$)/i.test(url)
  );
}

export interface ReporterDependencies {
  readonly native: Pick<Spec, 'readReports' | 'writeReports' | 'getCurrentRelease'>;
  readonly fetch: FetchLike;
  readonly platform: string;
}

export interface Reporter {
  retarget(target: ReportTarget): void;
  offered(releaseId: string): void;
  downloadStarted(releaseId: string): void;
  downloaded(releaseId: string): void;
  /** What an install answered, whoever asked for it. */
  installed(releaseId: string, code: InstallCode): void;
  confirmed(): void;
  /** The app asked for a retreat: what is staged now was not rolled back by the library. */
  retreatRequested(): void;
  /** Stops for good: nothing is stored or sent from here on. */
  close(): void;
}

export function createReporter(
  { native, fetch, platform }: ReporterDependencies,
  initial: ReportTarget,
  /** The app asked for a retreat before reports were on: what native says already shows it. */
  retreated = false,
): Reporter {
  let target = initial;
  let state: ReportState | null = null;
  // Set once, from what runs in this JavaScript instance.
  let release: NativeCurrentRelease | null = null;
  // What was recorded before the file had been read. Null afterwards.
  let early: (() => void)[] | null = [];
  let closed = false;
  let sending = false;

  function save(): void {
    if (closed || state === null) return;
    // Calls reach native in the order made, so the last state written is the one kept.
    void native.writeReports(JSON.stringify(state)).catch(() => false);
  }

  function whenReady(action: () => void): void {
    if (closed) return;
    if (early === null) action();
    else early.push(action);
  }

  function add(
    type: ReportEventType,
    releaseId: string,
    detail: InstallCode | null = null,
  ): boolean {
    if (state === null || release === null) return false;
    const { runtimeVersion, binaryVersion } = release;
    return addEvent(state, {
      type,
      releaseId,
      at: Date.now(),
      detail,
      runtimeVersion,
      binaryVersion,
    });
  }

  function record(type: ReportEventType, releaseId: string, detail?: InstallCode): void {
    whenReady(() => {
      if (!add(type, releaseId, detail)) return;
      save();
      void send();
    });
  }

  /** What became of the release staged by an earlier start. Unsure means saying nothing. */
  function reviewStaged(current: NativeCurrentRelease): void {
    const staged = state?.staged;
    if (state === null || staged === null || staged === undefined) return;
    const sameBuild =
      staged.binaryVersion === current.binaryVersion &&
      staged.runtimeVersion === current.runtimeVersion;
    if (retreated || !sameBuild) {
      state.staged = null;
    } else if (current.running === staged.releaseId) {
      add('installed', staged.releaseId);
    } else if (current.pending !== staged.releaseId) {
      // Gone. It was rolled back only if nothing else waits and we are back where it was staged
      // from, or on the app's own bundle; anything else was staged without this code hearing of it.
      const back = current.running === staged.from || current.running === null;
      if (current.pending === null && back) add('rolled_back', staged.releaseId);
      state.staged = null;
    }
  }

  async function post(batch: QueuedBatch): Promise<boolean> {
    const first = batch.events[0];
    if (state === null || first === undefined) return false;
    const now = Date.now();
    const body: ReportBatch = {
      batch_id: batch.id,
      client_id: state.clientId,
      app_id: target.appId,
      channel: target.channel,
      platform,
      runtime_version: first.runtimeVersion,
      binary_version: first.binaryVersion,
      events: batch.events.map((event) => ({
        type: event.type,
        release_id: event.releaseId,
        at_offset_ms: Math.max(0, now - event.at),
        detail: event.detail,
      })),
    };
    const timeout = new AbortController();
    const timer = setTimeout(() => timeout.abort(), SEND_TIMEOUT_MILLIS);
    try {
      const response = await fetch(target.url, {
        method: 'POST',
        headers: { accept: 'application/json', 'content-type': 'application/json' },
        body: JSON.stringify(body),
        signal: timeout.signal,
      });
      return response.ok;
    } catch {
      return false;
    } finally {
      clearTimeout(timer);
    }
  }

  /** One at a time. A batch that fails waits for the next event or the next start. */
  async function send(): Promise<void> {
    if (sending) return;
    sending = true;
    // So that what is recorded in the same breath goes together.
    await Promise.resolve();
    let batch = closed || state === null ? null : nextBatch(state);
    while (batch !== null) {
      save();
      if (!(await post(batch)) || closed || state === null) break;
      if (state.batch?.id === batch.id) state.batch = null;
      save();
      batch = nextBatch(state);
    }
    sending = false;
  }

  async function start(): Promise<void> {
    // Both asked at once, so that a retreat the app asks for afterwards comes after them.
    const [current, text] = await Promise.all([native.getCurrentRelease(), native.readReports()]);
    // Null: OTA is off, and there is nothing to report on.
    if (closed || current === null) {
      closed = true;
      return;
    }
    release = current;
    state = (text === null ? null : parseState(text)) ?? freshState();
    const before = JSON.stringify(state);
    reviewStaged(current);
    const waiting = early ?? [];
    early = null;
    if (JSON.stringify(state) !== before) save();
    waiting.forEach((action) => action());
    void send();
  }

  // A file that cannot be read is left alone, and nothing is reported in this start.
  start().catch(() => {
    closed = true;
  });

  return {
    retarget(next) {
      target = next;
    },
    offered: (releaseId) => record('offered', releaseId),
    downloadStarted: (releaseId) => record('download_started', releaseId),
    downloaded: (releaseId) => record('downloaded', releaseId),
    installed(releaseId, code) {
      if (VERIFY_FAILURES.includes(code)) record('verify_failed', releaseId, code);
      if (code !== 'STAGED' && code !== 'ALREADY_PENDING') return;
      whenReady(() => {
        if (state === null || release === null) return;
        if (state.staged?.releaseId !== releaseId) {
          const { running: from, runtimeVersion, binaryVersion } = release;
          state.staged = { releaseId, from, runtimeVersion, binaryVersion };
          save();
        }
      });
      if (code === 'STAGED') record('staged', releaseId);
    },
    confirmed() {
      whenReady(() => {
        const running = release?.running;
        if (typeof running === 'string') record('confirmed', running);
      });
    },
    retreatRequested() {
      whenReady(() => {
        if (state === null) return;
        state.staged = null;
        save();
      });
    },
    close() {
      closed = true;
    },
  };
}
