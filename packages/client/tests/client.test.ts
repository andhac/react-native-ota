import { readFileSync } from 'node:fs';
import type { ReleaseOffer } from '@rnota/protocol';
import { afterEach, describe, expect, it, vi } from 'vitest';

import { createOtaClient, type FetchLike } from '../src/api/client.ts';
import { INSTALL_CODES, INSTALL_PHASES, type InstallProgress } from '../src/api/types.ts';
import type {
  NativeInstallProgress,
  NativeInstallResult,
  NativeRelease,
  Spec,
} from '../src/native/NativeRNOta.ts';

const config = { serverUrl: 'https://ota.example.com', appId: 'app', channel: 'production' };

const release: ReleaseOffer = {
  id: 'rel_1',
  runtime_version: '1',
  mandatory: false,
  install_mode: 'ON_NEXT_RESTART',
  package: { url: 'https://cdn.example.com/rel_1.zip' },
  manifest: '{"releaseId":"rel_1"}',
  signature: 'c2lnbmF0dXJl',
};

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (error: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

const result = (code: string, extra: Partial<NativeInstallResult> = {}): NativeInstallResult => ({
  code,
  detail: null,
  httpStatus: null,
  ...extra,
});

function fakeNative(overrides: Partial<Spec> = {}) {
  const listeners = new Set<(event: NativeInstallProgress) => void | Promise<void>>();
  const mocks = {
    install: vi.fn(async (_release: NativeRelease, _requestId: string) => result('STAGED')),
    cancelInstall: vi.fn((_requestId: string) => {}),
    notifyAppReady: vi.fn(async () => true),
    rollbackToEmbedded: vi.fn(async () => true),
    rollbackToPrevious: vi.fn(async () => true),
    applyUpdate: vi.fn(async () => true),
    getCurrentRelease: vi.fn(async () => ({
      running: null as string | null,
      pending: null,
      runtimeVersion: '1',
      binaryVersion: '1.0+1',
    })),
    onInstallProgress: vi.fn((listener: (event: NativeInstallProgress) => void) => {
      listeners.add(listener);
      return { remove: () => void listeners.delete(listener) };
    }),
  };
  const native = { ...mocks, ...overrides } as unknown as Spec;
  const emit = (event: NativeInstallProgress) => listeners.forEach((listener) => listener(event));
  return { native, mocks, listeners, emit };
}

function respond(body: string, status = 200) {
  return vi.fn<FetchLike>(async () => ({
    ok: status >= 200 && status < 300,
    status,
    text: async () => body,
  }));
}

const updateBody = (fields: Record<string, unknown> = {}) =>
  JSON.stringify({ action: 'update', release: { ...release, ...fields } });

function fakeAppState() {
  const listeners: ((state: string) => void)[] = [];
  return {
    listeners,
    addEventListener(_type: 'change', listener: (state: string) => void) {
      listeners.push(listener);
    },
    go: (state: string) => listeners.forEach((listener) => listener(state)),
  };
}

function client(
  native: Spec | null,
  fetch: FetchLike = respond('{"action":"none"}'),
  appState = fakeAppState(),
) {
  const ota = createOtaClient({ native, platform: 'android', fetch, appState });
  ota.configure(config);
  return ota;
}

afterEach(() => {
  vi.useRealTimers();
});

describe('install results', () => {
  const successes = ['STAGED', 'ALREADY_PENDING', 'ALREADY_ACTIVE'];

  it.each(INSTALL_CODES)('passes %s through', async (code) => {
    const { native } = fakeNative({ install: async () => result(code) });
    expect(await client(native).install(release)).toEqual({ code, ok: successes.includes(code) });
  });

  it('keeps the HTTP status and detail', async () => {
    const { native } = fakeNative({
      install: async () => result('NETWORK', { httpStatus: 503, detail: 'unavailable' }),
    });
    expect(await client(native).install(release)).toEqual({
      code: 'NETWORK',
      ok: false,
      httpStatus: 503,
      detail: 'unavailable',
    });
  });

  it('reports a code from a newer native half as UNKNOWN', async () => {
    const { native } = fakeNative({ install: async () => result('SOMETHING_NEW') });
    expect(await client(native).install(release)).toEqual({
      code: 'UNKNOWN',
      ok: false,
      detail: 'SOMETHING_NEW',
    });
  });

  it('rejects only when the bridge itself fails, and lets go of the listener', async () => {
    const { native, listeners } = fakeNative({
      install: async () => Promise.reject(new Error('bridge')),
    });
    await expect(client(native).install(release, { onProgress: () => {} })).rejects.toThrow(
      'bridge',
    );
    expect(listeners.size).toBe(0);
  });

  it('knows the same codes and phases as both native halves', () => {
    const source = (path: string) => readFileSync(new URL(`../${path}`, import.meta.url), 'utf8');
    const kotlin = source('android/src/main/java/com/rnota/installer/InstallTypes.kt');
    const swift = source('ios/RNOta/Installer/InstallTypes.swift');
    const names = (text: string, pattern: RegExp) =>
      [...text.matchAll(pattern)].map((match) => match[1]);
    const kotlinEnum = (name: string) =>
      names(kotlin.split(`enum class ${name} {`)[1]!.split('\n}')[0]!, /^\s*([A-Z][A-Z_]+),/gm);
    const swiftEnum = (name: string) =>
      names(swift.split(`enum ${name}: String`)[1]!.split('\n}')[0]!, /= "([A-Z_]+)"/g);

    expect(kotlinEnum('InstallCode')).toEqual([...INSTALL_CODES]);
    expect(swiftEnum('InstallCode')).toEqual([...INSTALL_CODES]);
    expect(kotlinEnum('InstallPhase')).toEqual([...INSTALL_PHASES]);
    expect(swiftEnum('InstallPhase')).toEqual([...INSTALL_PHASES]);
  });
});

describe('install progress', () => {
  it('delivers only this install, then stops listening', async () => {
    const native_ = fakeNative();
    native_.mocks.install.mockImplementation(async (_release, requestId) => {
      const event = { releaseId: 'rel_1', receivedBytes: null, totalBytes: null };
      native_.emit({ ...event, requestId, phase: 'DOWNLOADING', receivedBytes: 0, totalBytes: 10 });
      native_.emit({ ...event, requestId: 'another', phase: 'DOWNLOADING', receivedBytes: 9 });
      native_.emit({ ...event, requestId, phase: 'SOMETHING_NEW' });
      native_.emit({ ...event, requestId, phase: 'VERIFYING' });
      return result('STAGED');
    });
    const seen: InstallProgress[] = [];

    await client(native_.native).install(release, { onProgress: (p) => seen.push(p) });

    expect(seen).toEqual([
      { releaseId: 'rel_1', phase: 'DOWNLOADING', receivedBytes: 0, totalBytes: 10 },
      { releaseId: 'rel_1', phase: 'VERIFYING' },
    ]);
    expect(native_.listeners.size).toBe(0);
  });

  it('gives every install its own request id', async () => {
    const { native, mocks } = fakeNative();
    const ota = client(native);
    await Promise.all([ota.install(release), ota.install(release)]);
    const [first, second] = mocks.install.mock.calls.map((call) => call[1]);
    expect(first).not.toBe(second);
  });
});

describe('cancelling an install', () => {
  it('does not call native for a signal already aborted', async () => {
    const { native, mocks } = fakeNative();
    const controller = new AbortController();
    controller.abort();
    expect(await client(native).install(release, { signal: controller.signal })).toEqual({
      code: 'CANCELLED',
      ok: false,
    });
    expect(mocks.install).not.toHaveBeenCalled();
  });

  it('cancels the running install and resolves with what native says', async () => {
    const running = deferred<NativeInstallResult>();
    const { native, mocks } = fakeNative();
    mocks.install.mockImplementation(() => running.promise);
    mocks.cancelInstall.mockImplementation(() => running.resolve(result('CANCELLED')));
    const controller = new AbortController();

    const installing = client(native).install(release, { signal: controller.signal });
    expect(mocks.cancelInstall).not.toHaveBeenCalled();
    controller.abort();

    expect(await installing).toEqual({ code: 'CANCELLED', ok: false });
    expect(mocks.cancelInstall).toHaveBeenCalledExactlyOnceWith(mocks.install.mock.calls[0]![1]);
  });

  it('ignores an abort after the install has finished', async () => {
    const { native, mocks } = fakeNative();
    const controller = new AbortController();
    await client(native).install(release, { signal: controller.signal });
    controller.abort();
    expect(mocks.cancelInstall).not.toHaveBeenCalled();
  });
});

describe('readiness and retreats', () => {
  it('reach native while an install is still running', async () => {
    const running = deferred<NativeInstallResult>();
    const { native } = fakeNative({ install: () => running.promise });
    const ota = client(native);
    let finished = false;
    const installing = ota.install(release).then(() => (finished = true));

    expect(await ota.notifyAppReady()).toBe(true);
    expect(await ota.rollbackToPrevious()).toBe(true);
    expect(await ota.rollbackToEmbedded()).toBe(true);
    expect(finished).toBe(false);

    running.resolve(result('STAGED'));
    await installing;
  });
});

describe('checking for an update', () => {
  it('asks with what native reports', async () => {
    const fetch = respond('{"action":"none"}');
    const { native } = fakeNative({
      getCurrentRelease: async () => ({
        running: 'rel 0',
        pending: null,
        runtimeVersion: '1&2',
        binaryVersion: '1.0+7',
      }),
    });
    const ota = client(native, fetch);
    ota.configure({ ...config, serverUrl: 'https://ota.example.com/base//' });

    expect(await ota.checkForUpdate()).toEqual({ action: 'none' });
    expect(fetch.mock.calls[0]![0]).toBe(
      'https://ota.example.com/base/v1/device/update?app_id=app&channel=production' +
        '&platform=android&runtime_version=1%262&binary_version=1.0%2B7&current_release=rel%200',
    );
  });

  it('says embedded when no release is running', async () => {
    const fetch = respond('{"action":"none"}');
    await client(fakeNative().native, fetch).checkForUpdate();
    expect(fetch.mock.calls[0]![0]).toMatch(/&current_release=embedded$/);
  });

  it('returns an update and a rollback', async () => {
    const { native } = fakeNative();
    expect(await client(native, respond(updateBody())).checkForUpdate()).toEqual({
      action: 'update',
      release,
    });
    const rollback = respond('{"action":"rollback","to_release":"embedded"}');
    expect(await client(native, rollback).checkForUpdate()).toEqual({
      action: 'rollback',
      toRelease: 'embedded',
    });
  });

  it('shares one request between calls made while it is running', async () => {
    const response = deferred<Awaited<ReturnType<FetchLike>>>();
    const fetch = vi.fn<FetchLike>(() => response.promise);
    const ota = client(fakeNative().native, fetch);

    const first = ota.checkForUpdate();
    const second = ota.checkForUpdate();
    expect(second).toBe(first);
    response.resolve({ ok: true, status: 200, text: async () => '{"action":"none"}' });
    await first;
    expect(fetch).toHaveBeenCalledTimes(1);

    await ota.checkForUpdate();
    expect(fetch).toHaveBeenCalledTimes(2);
  });

  it('does not share a request made for another configuration', async () => {
    const fetch = vi.fn<FetchLike>(() => new Promise(() => {}));
    const ota = client(fakeNative().native, fetch);
    const first = ota.checkForUpdate();
    ota.configure({ ...config, channel: 'staging' });
    expect(ota.checkForUpdate()).not.toBe(first);
  });

  it.each([
    ['not JSON', '<html>'],
    ['an empty body', ''],
    ['null', 'null'],
    ['an array', '[]'],
    ['no action', '{}'],
    ['an unknown action', '{"action":"wipe"}'],
    ['a rollback without a target', '{"action":"rollback"}'],
    ['an update without a release', '{"action":"update"}'],
    ['a release without a package', updateBody({ package: undefined })],
    ['a package without a url', updateBody({ package: {} })],
    ['an empty id', updateBody({ id: '' })],
    ['a numeric id', updateBody({ id: 1 })],
    ['a manifest sent as an object', updateBody({ manifest: { releaseId: 'rel_1' } })],
    ['no signature', updateBody({ signature: undefined })],
    ['mandatory as text', updateBody({ mandatory: 'false' })],
    ['an unknown install mode', updateBody({ install_mode: 'NOW' })],
  ])('treats %s as no update', async (_name, body) => {
    expect(await client(fakeNative().native, respond(body)).checkForUpdate()).toEqual({
      action: 'none',
      failure: 'MALFORMED_RESPONSE',
    });
  });

  it('treats an error status and a network failure as no update', async () => {
    const { native } = fakeNative();
    expect(await client(native, respond(updateBody(), 500)).checkForUpdate()).toEqual({
      action: 'none',
      failure: 'HTTP_STATUS',
    });
    const offline: FetchLike = async () => Promise.reject(new TypeError('offline'));
    expect(await client(native, offline).checkForUpdate()).toEqual({
      action: 'none',
      failure: 'NETWORK',
    });
  });

  it('gives up on a server that does not answer', async () => {
    vi.useFakeTimers();
    const silent: FetchLike = (_url, { signal }) =>
      new Promise((_resolve, reject) => {
        signal.addEventListener('abort', () => reject(new Error('aborted')));
      });
    const checking = client(fakeNative().native, silent).checkForUpdate();
    await vi.advanceTimersByTimeAsync(30_000);
    expect(await checking).toEqual({ action: 'none', failure: 'NETWORK' });
  });

  it('needs configure() first', async () => {
    const ota = createOtaClient({
      native: fakeNative().native,
      platform: 'ios',
      fetch: respond(''),
      appState: fakeAppState(),
    });
    await expect(ota.checkForUpdate()).rejects.toThrow('configure');
  });

  it('does not ask the server when OTA is off', async () => {
    const fetch = respond(updateBody());
    const { native } = fakeNative({ getCurrentRelease: async () => null });
    expect(await client(native, fetch).checkForUpdate()).toEqual({
      action: 'none',
      failure: 'NOT_CONFIGURED',
    });
    expect(fetch).not.toHaveBeenCalled();
  });
});

describe('the manifest', () => {
  // Written out as the server might send it: JSON escapes a re-encoder would write differently.
  const onTheWire = String.raw`"{\"name\": \"caf\u00e9 \\u00e9 ☕ 😀 \ud83d\ude00\",\n\t\"path\":\"a\/b\\c\",  \"n\": 1.50}\r\n"`;
  const signedText = '{"name": "café \\u00e9 ☕ 😀 😀",\n\t"path":"a/b\\c",  "n": 1.50}\r\n';

  it('reaches native as exactly the text the server holds', async () => {
    const body = updateBody({ manifest: 'MANIFEST' }).replace('"MANIFEST"', onTheWire);
    const { native, mocks } = fakeNative();
    const ota = client(native, respond(body));

    const found = await ota.checkForUpdate();
    if (found.action !== 'update') throw new Error(`expected an update, got ${found.action}`);
    await ota.install(found.release);

    const passed = mocks.install.mock.calls[0]![0];
    expect(Buffer.from(passed.manifest, 'utf8')).toEqual(Buffer.from(signedText, 'utf8'));
    expect(passed).toEqual({
      releaseId: 'rel_1',
      manifest: signedText,
      signature: release.signature,
      packageUrl: release.package.url,
    });
  });
});

describe('an app without the native module', () => {
  it('does nothing and does not crash', async () => {
    const fetch = respond(updateBody());
    const ota = client(null, fetch);
    expect(await ota.checkForUpdate()).toEqual({ action: 'none', failure: 'NOT_CONFIGURED' });
    expect(await ota.install(release)).toEqual({ code: 'NOT_CONFIGURED', ok: false });
    expect(await ota.notifyAppReady()).toBe(false);
    expect(await ota.rollbackToEmbedded()).toBe(false);
    expect(await ota.rollbackToPrevious()).toBe(false);
    expect(await ota.getCurrentRelease()).toBeNull();
    expect(fetch).not.toHaveBeenCalled();
  });
});

describe('sync', () => {
  const offered = () => respond(updateBody());

  it('confirms the running release, then checks and stages', async () => {
    const { native, mocks } = fakeNative();
    const fetch = offered();

    await expect(client(native, fetch).sync()).resolves.toEqual({
      status: 'staged',
      releaseId: 'rel_1',
      applying: false,
      mandatory: false,
    });
    expect(mocks.notifyAppReady.mock.invocationCallOrder[0]).toBeLessThan(
      fetch.mock.invocationCallOrder[0]!,
    );
    expect(mocks.install).toHaveBeenCalledOnce();
  });

  it('leaves the running release unconfirmed when asked to', async () => {
    const { native, mocks } = fakeNative();

    await client(native, offered()).sync({ notifyAppReady: false });

    expect(mocks.notifyAppReady).not.toHaveBeenCalled();
  });

  it('resolves when offline, and still confirms', async () => {
    const { native, mocks } = fakeNative();
    const offline = vi.fn<FetchLike>(async () => {
      throw new TypeError('offline');
    });

    await expect(client(native, offline).sync()).resolves.toEqual({
      status: 'checkFailed',
      failure: 'NETWORK',
    });
    expect(mocks.notifyAppReady).toHaveBeenCalledOnce();
    expect(mocks.install).not.toHaveBeenCalled();
  });

  it('says up to date when there is nothing newer', async () => {
    const { native } = fakeNative();
    await expect(client(native).sync()).resolves.toEqual({ status: 'upToDate' });

    const active = fakeNative({ install: vi.fn(async () => result('ALREADY_ACTIVE')) });
    await expect(client(active.native, offered()).sync()).resolves.toEqual({ status: 'upToDate' });
  });

  it('reports a release that was already waiting as staged', async () => {
    const { native } = fakeNative({ install: vi.fn(async () => result('ALREADY_PENDING')) });

    await expect(client(native, offered()).sync()).resolves.toEqual({
      status: 'staged',
      releaseId: 'rel_1',
      applying: false,
      mandatory: false,
    });
  });

  it('says when the release is required, and leaves the reload to the app', async () => {
    const { native, mocks } = fakeNative();
    const required = respond(updateBody({ mandatory: true }));

    await expect(client(native, required).sync()).resolves.toEqual({
      status: 'staged',
      releaseId: 'rel_1',
      applying: false,
      mandatory: true,
    });
    expect(mocks.applyUpdate).not.toHaveBeenCalled();
  });

  it('reports why a release was not installed', async () => {
    const { native } = fakeNative({
      install: vi.fn(async () => result('ROLLED_BACK_RELEASE')),
    });

    await expect(client(native, offered()).sync()).resolves.toEqual({
      status: 'installFailed',
      releaseId: 'rel_1',
      result: { code: 'ROLLED_BACK_RELEASE', ok: false },
    });
  });

  it('passes on a retreat without applying it', async () => {
    const { native, mocks } = fakeNative();
    const retreat = respond('{"action":"rollback","to_release":"rel_0"}');

    await expect(client(native, retreat).sync()).resolves.toEqual({
      status: 'rollbackRequested',
      toRelease: 'rel_0',
    });
    expect(mocks.rollbackToPrevious).not.toHaveBeenCalled();
    expect(mocks.install).not.toHaveBeenCalled();
  });

  it('shares one run between calls made while it is running', async () => {
    const installing = deferred<NativeInstallResult>();
    const { native, mocks } = fakeNative({ install: vi.fn(() => installing.promise) });
    const fetch = offered();
    const ota = client(native, fetch);
    const progress = vi.fn();

    const first = ota.sync({ notifyAppReady: false, onProgress: progress });
    const second = ota.sync();
    installing.resolve(result('STAGED'));

    await expect(first).resolves.toEqual({
      status: 'staged',
      releaseId: 'rel_1',
      applying: false,
      mandatory: false,
    });
    await expect(second).resolves.toEqual({
      status: 'staged',
      releaseId: 'rel_1',
      applying: false,
      mandatory: false,
    });
    expect(fetch).toHaveBeenCalledOnce();
    expect(native.install).toHaveBeenCalledOnce();
    // The second call confirms although the first did not ask to.
    expect(mocks.notifyAppReady).toHaveBeenCalledOnce();

    await ota.sync();
    expect(fetch).toHaveBeenCalledTimes(2);
  });

  it('goes on when confirming fails, and says so', async () => {
    const { native } = fakeNative({
      notifyAppReady: vi.fn(async () => {
        throw new Error('disk full');
      }),
    });

    await expect(client(native, offered()).sync()).resolves.toEqual({
      status: 'staged',
      releaseId: 'rel_1',
      applying: false,
      mandatory: false,
      confirmError: 'Error: disk full',
    });
  });

  it('resolves when the native module fails', async () => {
    const { native } = fakeNative({
      install: vi.fn(async () => {
        throw new Error('bridge gone');
      }),
    });

    await expect(client(native, offered()).sync()).resolves.toEqual({
      status: 'failed',
      detail: 'Error: bridge gone',
    });
  });

  it('answers in an app without the native module', async () => {
    await expect(client(null).sync()).resolves.toEqual({
      status: 'checkFailed',
      failure: 'NOT_CONFIGURED',
    });
  });

  it('needs configure() first', async () => {
    const ota = createOtaClient({
      native: null,
      platform: 'android',
      fetch: respond('{}'),
      appState: fakeAppState(),
    });

    await expect(ota.sync()).rejects.toThrow('configure');
  });
});

describe('applying without a restart', () => {
  it('is never asked for unless the app does', async () => {
    const { native, mocks } = fakeNative();

    await client(native, respond(updateBody())).sync();

    expect(mocks.applyUpdate).not.toHaveBeenCalled();
  });

  it('reloads after sync() staged a release, when told to', async () => {
    const { native, mocks } = fakeNative();

    await expect(client(native, respond(updateBody())).sync({ applyNow: true })).resolves.toEqual({
      status: 'staged',
      releaseId: 'rel_1',
      applying: true,
      mandatory: false,
    });
    expect(mocks.applyUpdate).toHaveBeenCalledOnce();
  });

  it('does not reload when sync() staged nothing', async () => {
    const { native, mocks } = fakeNative();

    await client(native).sync({ applyNow: true });

    expect(mocks.applyUpdate).not.toHaveBeenCalled();
  });

  it('says so when native will not reload', async () => {
    const refused = fakeNative({ applyUpdate: vi.fn(async () => false) });
    const broken = fakeNative({
      applyUpdate: vi.fn(async () => {
        throw new Error('unreadable');
      }),
    });

    for (const { native } of [refused, broken]) {
      await expect(
        client(native, respond(updateBody())).sync({ applyNow: true }),
      ).resolves.toMatchObject({ status: 'staged', applying: false });
    }
  });

  it('asks native once for calls that share a run', async () => {
    const { native, mocks } = fakeNative();
    const ota = client(native, respond(updateBody()));

    const results = await Promise.all([ota.sync({ applyNow: true }), ota.sync({ applyNow: true })]);

    expect(results.map((r) => r.status === 'staged' && r.applying)).toEqual([true, true]);
    expect(mocks.applyUpdate).toHaveBeenCalledOnce();
  });

  it('asks native again after a refusal', async () => {
    const applyUpdate = vi.fn(async () => false);
    const ota = client(fakeNative({ applyUpdate }).native);

    await ota.applyUpdate();
    await ota.applyUpdate();

    expect(applyUpdate).toHaveBeenCalledTimes(2);
  });

  it('answers false on a native half without the method, or without any', async () => {
    const older = fakeNative({ applyUpdate: undefined as never });

    await expect(client(older.native).applyUpdate()).resolves.toBe(false);
    await expect(client(null).applyUpdate()).resolves.toBe(false);
  });
});

describe('update rules', () => {
  const offered = (changes: Partial<ReleaseOffer> = {}) => respond(updateBody(changes));
  const onResume = () => offered({ install_mode: 'ON_NEXT_RESUME' });

  /** Goes to the background for that long and comes back. */
  async function away(appState: ReturnType<typeof fakeAppState>, seconds: number) {
    appState.go('background');
    vi.advanceTimersByTime(seconds * 1000);
    appState.go('active');
    await vi.advanceTimersByTimeAsync(0);
  }

  it("follows the server's install mode", async () => {
    const { native, mocks } = fakeNative();

    await expect(
      client(native, offered({ install_mode: 'IMMEDIATE' })).sync(),
    ).resolves.toMatchObject({ status: 'staged', applying: true });
    expect(mocks.applyUpdate).toHaveBeenCalledOnce();
  });

  it("puts the app's install mode before the server's", async () => {
    const { native, mocks } = fakeNative();
    const ota = client(native, offered({ install_mode: 'IMMEDIATE' }));

    await expect(ota.sync({ installMode: 'ON_NEXT_RESTART' })).resolves.toMatchObject({
      applying: false,
    });
    expect(mocks.applyUpdate).not.toHaveBeenCalled();
  });

  it('never reloads into a required release by itself, and leaves that to the app', async () => {
    vi.useFakeTimers();
    const { native, mocks } = fakeNative();
    const appState = fakeAppState();
    const ota = client(native, offered({ mandatory: true, install_mode: 'IMMEDIATE' }), appState);

    for (const installMode of ['IMMEDIATE', 'ON_NEXT_RESUME'] as const) {
      await expect(ota.sync({ installMode, applyNow: true })).resolves.toMatchObject({
        applying: false,
        mandatory: true,
      });
    }
    await away(appState, 3600);
    expect(mocks.applyUpdate).not.toHaveBeenCalled();
    await expect(ota.applyUpdate()).resolves.toBe(true);
  });

  it.each([true, false])(
    'says staged again for a release still waiting (required %s)',
    async (mandatory) => {
      const install = vi
        .fn(async () => result('ALREADY_PENDING'))
        .mockImplementationOnce(async () => result('STAGED'));
      const { native } = fakeNative({ install });
      const ota = client(native, offered({ mandatory }));
      const staged = { status: 'staged', releaseId: 'rel_1', applying: false, mandatory };

      await expect(ota.sync()).resolves.toEqual(staged);
      await expect(ota.sync()).resolves.toEqual(staged);
      expect(install).toHaveBeenCalledTimes(2);
    },
  );

  it('applies on resume only after long enough in the background, and once', async () => {
    vi.useFakeTimers();
    const { native, mocks } = fakeNative();
    const appState = fakeAppState();

    await expect(client(native, onResume(), appState).sync()).resolves.toMatchObject({
      applying: false,
    });
    appState.go('inactive');
    appState.go('active');
    await away(appState, 299);
    expect(mocks.applyUpdate).not.toHaveBeenCalled();

    await away(appState, 300);
    await away(appState, 300);
    expect(mocks.applyUpdate).toHaveBeenCalledOnce();
  });

  it('takes the minimum background time from the app', async () => {
    vi.useFakeTimers();
    const { native, mocks } = fakeNative();
    const appState = fakeAppState();

    await client(native, onResume(), appState).sync({ minimumBackgroundSeconds: 0 });
    await away(appState, 0);

    expect(mocks.applyUpdate).toHaveBeenCalledOnce();
  });

  it('counts the time in the background from before the release was staged', async () => {
    vi.useFakeTimers();
    const installing = deferred<NativeInstallResult>();
    const { native, mocks } = fakeNative({ install: vi.fn(() => installing.promise) });
    const appState = fakeAppState();
    const syncing = client(native, onResume(), appState).sync();

    appState.go('background');
    installing.resolve(result('STAGED'));
    await syncing;
    vi.advanceTimersByTime(300_000);
    appState.go('active');

    expect(mocks.applyUpdate).toHaveBeenCalledOnce();
    expect(appState.listeners).toHaveLength(1);
  });

  it('holds an immediate reload until every critical section has ended', async () => {
    const { native, mocks } = fakeNative();
    const ota = client(native, offered({ install_mode: 'IMMEDIATE' }));
    const first = ota.markCriticalSection();
    const second = ota.markCriticalSection();

    await expect(ota.sync()).resolves.toMatchObject({ status: 'staged', applying: false });
    first();
    first();
    expect(mocks.applyUpdate).not.toHaveBeenCalled();

    second();
    second();
    expect(mocks.applyUpdate).toHaveBeenCalledOnce();
  });

  it('refuses applyUpdate() in a critical section, and does not do it later', async () => {
    const { native, mocks } = fakeNative();
    const ota = client(native);
    const done = ota.markCriticalSection();

    await expect(ota.applyUpdate()).resolves.toBe(false);
    done();

    expect(mocks.applyUpdate).not.toHaveBeenCalled();
    await expect(ota.applyUpdate()).resolves.toBe(true);
  });

  it('skips a resume during a critical section and takes the next one', async () => {
    vi.useFakeTimers();
    const { native, mocks } = fakeNative();
    const appState = fakeAppState();
    const ota = client(native, onResume(), appState);
    await ota.sync();

    const done = ota.markCriticalSection();
    await away(appState, 300);
    done();
    expect(mocks.applyUpdate).not.toHaveBeenCalled();

    await away(appState, 300);
    expect(mocks.applyUpdate).toHaveBeenCalledOnce();
  });

  it.each(['rollbackToEmbedded', 'rollbackToPrevious'] as const)(
    'owes no reload after %s',
    async (retreat) => {
      vi.useFakeTimers();
      const { native, mocks } = fakeNative();
      const appState = fakeAppState();
      const ota = client(native, onResume(), appState);
      await ota.sync();

      await ota[retreat]();
      await away(appState, 300);

      expect(mocks.applyUpdate).not.toHaveBeenCalled();
    },
  );

  it('owes no reload once a required release has taken the place of the waiting one', async () => {
    vi.useFakeTimers();
    const { native, mocks } = fakeNative();
    const appState = fakeAppState();
    const fetch = onResume();
    const ota = client(native, fetch, appState);
    await ota.sync();

    fetch.mockImplementation(offered({ id: 'rel_2', mandatory: true }));
    await ota.sync();
    await away(appState, 300);

    expect(mocks.applyUpdate).not.toHaveBeenCalled();
  });

  it('owes no reload for a release that install() put in its place', async () => {
    vi.useFakeTimers();
    const { native, mocks } = fakeNative();
    const appState = fakeAppState();
    const ota = client(native, onResume(), appState);
    await ota.sync();

    await ota.install({ ...release, id: 'rel_2' });
    await away(appState, 300);

    expect(mocks.applyUpdate).not.toHaveBeenCalled();
  });

  it('still owes the reload after a later run that staged nothing', async () => {
    vi.useFakeTimers();
    const { native, mocks } = fakeNative();
    const appState = fakeAppState();
    const fetch = onResume();
    const ota = client(native, fetch, appState);
    await ota.sync();

    fetch.mockImplementation(async () => {
      throw new TypeError('offline');
    });
    await expect(ota.sync()).resolves.toMatchObject({ status: 'checkFailed' });
    await away(appState, 300);

    expect(mocks.applyUpdate).toHaveBeenCalledOnce();
  });

  it('keeps one call wanting it now above another waiting for the next resume', async () => {
    const { native, mocks } = fakeNative();
    const ota = client(native, onResume());
    const done = ota.markCriticalSection();

    await Promise.all([ota.sync({ applyNow: true }), ota.sync()]);
    done();

    expect(mocks.applyUpdate).toHaveBeenCalledOnce();
  });
});
