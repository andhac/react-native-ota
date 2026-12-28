import type { ReportBatch } from '@rnota/protocol';
import { afterEach, describe, expect, it, vi } from 'vitest';

import { createOtaClient, type FetchLike } from '../src/api/client.ts';
import type { OtaConfig } from '../src/api/types.ts';
import type {
  NativeInstallProgress,
  NativeInstallResult,
  Spec,
} from '../src/native/NativeRNOta.ts';
import { isReportUrl } from '../src/telemetry/TelemetryClient.ts';
import { MAX_QUEUED_EVENTS } from '../src/telemetry/reportState.ts';

const REPORTS_URL = 'https://ota.example.com/v1/device/events';
const off: OtaConfig = {
  serverUrl: 'https://ota.example.com',
  appId: 'app',
  channel: 'production',
};
const on: OtaConfig = { ...off, reports: { url: REPORTS_URL } };

const settle = () => new Promise<void>((resolve) => setTimeout(resolve, 0));

/** A phone and its server: the report file and the OTA state outlive each start of the app. */
function device() {
  const disk = { text: null as string | null };
  const ota = {
    running: null as string | null,
    pending: null as string | null,
    runtimeVersion: '1',
    binaryVersion: '1.0+1',
  };
  const server = { offers: 'rel_1' as string | null, events: 202 };
  const posts: ReportBatch[] = [];
  const answers = { install: 'STAGED' };
  /** A build of the app with reports switched off: native deletes the file and will not read it. */
  const build = { reportsDisabled: false };
  const listeners = new Set<(event: NativeInstallProgress) => void>();

  const mocks = {
    getCurrentRelease: vi.fn(async (): Promise<typeof ota | null> => ({ ...ota })),
    readReports: vi.fn(async () => {
      if (!build.reportsDisabled) return disk.text;
      disk.text = null;
      throw new Error('usage reports are switched off in this build');
    }),
    writeReports: vi.fn(async (text: string | null) => {
      disk.text = build.reportsDisabled ? null : text;
      return !build.reportsDisabled || text === null;
    }),
    install: vi.fn(
      async (release: { releaseId: string }, requestId: string): Promise<NativeInstallResult> => {
        for (const phase of ['DOWNLOADING', 'VERIFYING']) {
          listeners.forEach((listener) =>
            listener({
              requestId,
              releaseId: release.releaseId,
              phase,
              receivedBytes: null,
              totalBytes: null,
            }),
          );
        }
        if (answers.install === 'STAGED') ota.pending = release.releaseId;
        return { code: answers.install, detail: '/data/user/0/secret', httpStatus: null };
      },
    ),
    cancelInstall: vi.fn(),
    notifyAppReady: vi.fn(async () => ota.running !== null),
    rollbackToEmbedded: vi.fn(async () => {
      ota.pending = null;
      return true;
    }),
    rollbackToPrevious: vi.fn(async () => {
      ota.pending = null;
      return true;
    }),
    applyUpdate: vi.fn(async () => true),
    onInstallProgress: vi.fn((listener: (event: NativeInstallProgress) => void) => {
      listeners.add(listener);
      return { remove: () => void listeners.delete(listener) };
    }),
  };
  const native = mocks as unknown as Spec;

  const fetch = vi.fn<FetchLike>(async (_url, init) => {
    if (init.method === 'POST') {
      posts.push(JSON.parse(init.body!) as ReportBatch);
      return { ok: server.events < 300, status: server.events, text: async () => '' };
    }
    const body =
      server.offers === null
        ? { action: 'none' }
        : {
            action: 'update',
            release: {
              id: server.offers,
              runtime_version: '1',
              mandatory: false,
              install_mode: 'ON_NEXT_RESTART',
              package: { url: 'https://cdn.example.com/a.zip' },
              manifest: '{}',
              signature: 'c2ln',
            },
          };
    return { ok: true, status: 200, text: async () => JSON.stringify(body) };
  });

  /** A new JavaScript instance over the same phone. */
  async function start(config: OtaConfig = on) {
    const client = createOtaClient({
      native,
      platform: 'android',
      fetch,
      appState: { addEventListener: () => undefined },
    });
    client.configure(config);
    await settle();
    return client;
  }

  /** `type:release` of everything sent so far, each batch once however often it was tried. */
  function reported(): string[] {
    const batches = new Map(posts.map((post) => [post.batch_id, post]));
    return [...batches.values()].flatMap((post) =>
      post.events.map((event) => `${event.type}:${event.release_id}`),
    );
  }

  /** The release is staged by one start; `after` is what the phone shows at the next. */
  async function stageThen(after: Partial<typeof ota>) {
    const client = await start();
    await client.sync({ notifyAppReady: false });
    await settle();
    Object.assign(ota, after);
    server.offers = null;
    return client;
  }

  return {
    ...{ disk, ota, server, posts, answers, build, mocks, native, fetch },
    ...{ start, reported, stageThen },
  };
}

afterEach(() => {
  vi.restoreAllMocks();
});

describe('usage reports are off', () => {
  it('unless configure() says where to send them', async () => {
    const phone = device();
    const client = await phone.start(off);

    await client.sync();
    await settle();

    expect(phone.posts).toEqual([]);
    expect(phone.mocks.readReports).not.toHaveBeenCalled();
    expect(phone.mocks.writeReports.mock.calls).toEqual([[null]]);
    expect(phone.mocks.onInstallProgress).not.toHaveBeenCalled();
    expect(phone.disk.text).toBeNull();
  });

  it('and switching them off deletes the queue and the client id', async () => {
    const phone = device();
    phone.server.events = 500;
    await (await phone.start()).sync();
    await settle();
    const first = phone.posts[0]!.client_id;
    expect(phone.disk.text).not.toBeNull();

    await phone.start(off);
    expect(phone.disk.text).toBeNull();

    phone.server.events = 202;
    phone.posts.length = 0;
    phone.server.offers = 'rel_2';
    await (await phone.start()).sync();
    await settle();
    expect(phone.reported()).not.toContain('offered:rel_1');
    expect(phone.posts[0]!.client_id).not.toBe(first);
  });

  it('in a build with reports switched off, whatever its JavaScript asks for', async () => {
    const phone = device();
    phone.server.events = 500;
    await (await phone.start()).sync();
    await settle();
    expect(phone.disk.text).not.toBeNull();
    phone.posts.length = 0;
    phone.mocks.writeReports.mockClear();
    phone.build.reportsDisabled = true;
    phone.server.offers = 'rel_2';

    const client = await phone.start();
    client.configure({ ...off, reports: { url: 'https://elsewhere.example.com/e' } });
    await settle();
    await expect(client.sync()).resolves.toMatchObject({ status: 'staged', releaseId: 'rel_2' });
    await expect(client.rollbackToPrevious()).resolves.toBe(true);
    await settle();

    expect(phone.posts).toEqual([]);
    expect(phone.mocks.writeReports).not.toHaveBeenCalled();
    expect(phone.disk.text).toBeNull();
  });

  it('and nothing is written by a send that was still under way', async () => {
    const phone = device();
    let answer!: () => void;
    const client = await phone.start();
    phone.fetch.mockImplementationOnce(phone.fetch.getMockImplementation()!);
    phone.fetch.mockImplementationOnce(
      () =>
        new Promise((resolve) => {
          answer = () => resolve({ ok: true, status: 202, text: async () => '' });
        }),
    );
    await client.sync({ notifyAppReady: false });
    await settle();

    client.configure(off);
    answer();
    await settle();

    expect(phone.disk.text).toBeNull();
  });

  it('in an app whose native half cannot keep them', async () => {
    const phone = device();
    const old = phone.mocks as { readReports?: unknown; writeReports?: unknown };
    delete old.readReports;
    delete old.writeReports;

    await expect((await phone.start()).sync()).resolves.toMatchObject({ status: 'staged' });
    await settle();

    expect(phone.posts).toEqual([]);
  });

  it('when OTA is off', async () => {
    const phone = device();
    phone.mocks.getCurrentRelease.mockImplementation(async () => null);

    await (await phone.start()).sync();
    await settle();

    expect(phone.posts).toEqual([]);
    expect(phone.disk.text).toBeNull();
  });

  it.each([
    ['https://ota.example.com/e', true],
    ['http://localhost:8787/e', true],
    ['http://127.0.0.1/e', true],
    ['http://ota.example.com/e', false],
    ['http://localhost.example.com/e', false],
    ['http://localhost:80@example.com/e', false],
    ['http://10.0.2.2/e', false],
    ['ftp://localhost/e', false],
    ['https://', false],
  ])('takes %s as an address: %s', (url, accepted) => {
    expect(isReportUrl(url)).toBe(accepted);
  });

  it('for an address that is not safe, with a warning', async () => {
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => undefined);
    const phone = device();

    await (await phone.start({ ...off, reports: { url: 'http://example.com/e' } })).sync();
    await settle();

    expect(warn).toHaveBeenCalledOnce();
    expect(phone.posts).toEqual([]);
  });
});

describe('what a report holds', () => {
  it('is these fields and no others', async () => {
    const phone = device();

    await (await phone.start()).sync();
    await settle();

    const post = phone.posts[0]!;
    expect(Object.keys(post).sort()).toEqual(
      [
        'app_id',
        'batch_id',
        'binary_version',
        'channel',
        'client_id',
        'events',
        'platform',
        'runtime_version',
      ].sort(),
    );
    expect(post).toMatchObject({
      app_id: 'app',
      channel: 'production',
      platform: 'android',
      runtime_version: '1',
      binary_version: '1.0+1',
    });
    for (const event of post.events) {
      expect(Object.keys(event).sort()).toEqual(['at_offset_ms', 'detail', 'release_id', 'type']);
      expect(event.detail).toBeNull();
      expect(event.at_offset_ms).toBeGreaterThanOrEqual(0);
    }
    const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/;
    expect(post.client_id).toMatch(uuid);
    expect(post.batch_id).toMatch(uuid);
    expect(JSON.stringify(phone.posts)).not.toContain('secret');
  });

  it('keeps the client id out of the update check', async () => {
    const phone = device();

    await (await phone.start()).sync();
    await settle();

    const checks = phone.fetch.mock.calls.filter(([, init]) => init.method !== 'POST');
    expect(checks).toHaveLength(1);
    expect(checks[0]![0]).not.toContain('client_id');
  });

  it('follows a release from offered to confirmed, each type once', async () => {
    const phone = device();
    const client = await phone.start();
    await client.sync();
    await client.sync();
    await settle();

    Object.assign(phone.ota, { running: 'rel_1', pending: null });
    phone.server.offers = null;
    await (await phone.start()).sync();
    await (await phone.start()).sync();
    await settle();

    expect(phone.reported()).toEqual([
      'offered:rel_1',
      'download_started:rel_1',
      'downloaded:rel_1',
      'staged:rel_1',
      'installed:rel_1',
      'confirmed:rel_1',
    ]);
  });

  it('says why a release did not verify', async () => {
    const phone = device();
    phone.answers.install = 'SIGNATURE_INVALID';

    await (await phone.start()).sync();
    await settle();

    const failed = phone.posts
      .flatMap((post) => post.events)
      .find((e) => e.type === 'verify_failed');
    expect(failed?.detail).toBe('SIGNATURE_INVALID');
    expect(phone.reported()).not.toContain('staged:rel_1');
  });
});

describe('inferring a rollback', () => {
  it('reports a staged release that is gone while the old one runs', async () => {
    const phone = device();
    phone.ota.running = 'rel_0';
    await phone.stageThen({ running: 'rel_0', pending: null });

    await phone.start();

    expect(phone.reported()).toContain('rolled_back:rel_1');
  });

  it('reports one that ran first and then left the phone on the app bundle', async () => {
    const phone = device();
    await phone.stageThen({ running: 'rel_1', pending: null });
    await phone.start();
    Object.assign(phone.ota, { running: null });

    await phone.start();

    expect(phone.reported()).toEqual(
      expect.arrayContaining(['installed:rel_1', 'rolled_back:rel_1']),
    );
  });

  it.each([
    ['it is still waiting', { pending: 'rel_1' }],
    ['the app has a new build', { pending: null, binaryVersion: '1.0+2' }],
    ['the app has a new runtime version', { pending: null, runtimeVersion: '2' }],
    ['something else is waiting', { pending: 'rel_2' }],
    [
      'something else runs, staged without this code hearing of it',
      { running: 'rel_2', pending: null },
    ],
  ])('says nothing when %s', async (_case, after) => {
    const phone = device();
    await phone.stageThen(after);

    await phone.start();

    expect(phone.reported()).not.toContain('rolled_back:rel_1');
  });

  it('says nothing for a release replaced by a newer one before it ran', async () => {
    const phone = device();
    const client = await phone.start();
    await client.sync();
    phone.server.offers = 'rel_2';
    await client.sync();
    await settle();
    Object.assign(phone.ota, { running: 'rel_2', pending: null });

    await phone.start();

    expect(phone.reported()).not.toContain('rolled_back:rel_1');
    expect(phone.reported()).toContain('installed:rel_2');
  });

  it.each(['rollbackToEmbedded', 'rollbackToPrevious'] as const)(
    'says nothing after %s, also after a restart',
    async (retreat) => {
      const phone = device();
      const client = await phone.stageThen({});

      await client[retreat]();
      await settle();
      await phone.start();

      expect(phone.reported()).not.toContain('rolled_back:rel_1');
    },
  );

  it('says nothing for a retreat asked for while the report file was still being read', async () => {
    const phone = device();
    await phone.stageThen({});
    const client = createOtaClient({
      native: phone.native,
      platform: 'android',
      fetch: phone.fetch,
      appState: { addEventListener: () => undefined },
    });

    client.configure(on);
    await client.rollbackToPrevious();
    await settle();
    await phone.start();

    expect(phone.reported()).not.toContain('rolled_back:rel_1');
  });

  it('says nothing for a retreat asked for before configure()', async () => {
    const phone = device();
    await phone.stageThen({});
    const client = createOtaClient({
      native: phone.native,
      platform: 'android',
      fetch: phone.fetch,
      appState: { addEventListener: () => undefined },
    });

    await client.rollbackToPrevious();
    client.configure(on);
    await settle();

    expect(phone.reported()).not.toContain('rolled_back:rel_1');
  });

  it('says nothing while OTA is off, and keeps what it knew', async () => {
    const phone = device();
    await phone.stageThen({ pending: null });
    phone.mocks.getCurrentRelease.mockImplementationOnce(async () => null);

    await phone.start();
    expect(phone.reported()).not.toContain('rolled_back:rel_1');

    await phone.start();
    expect(phone.reported()).toContain('rolled_back:rel_1');
  });
});

describe('the queue', () => {
  it('survives a restart and is sent again with the same batch id', async () => {
    const phone = device();
    phone.server.events = 503;
    await (await phone.start()).sync();
    await settle();
    const failed = phone.posts.at(-1)!;

    phone.server.events = 202;
    phone.posts.length = 0;
    await phone.start();
    await settle();

    expect(phone.posts[0]!.batch_id).toBe(failed.batch_id);
    expect(phone.posts[0]!.client_id).toBe(failed.client_id);
    expect(phone.reported()).toContain('staged:rel_1');

    phone.posts.length = 0;
    await phone.start();
    expect(phone.posts).toEqual([]);
  });

  it('keeps the newest events when it is full', async () => {
    const phone = device();
    phone.server.events = 500;
    const client = await phone.start();
    for (let n = 1; n <= MAX_QUEUED_EVENTS; n += 1) {
      phone.server.offers = `rel_${n}`;
      await client.checkForUpdate();
      await settle();
    }
    phone.server.offers = 'rel_last';
    await client.checkForUpdate();
    await settle();

    phone.server.events = 202;
    phone.posts.length = 0;
    await phone.start();
    await settle();

    const sent = phone.reported();
    expect(sent).toHaveLength(MAX_QUEUED_EVENTS);
    expect(sent).not.toContain('offered:rel_1');
    expect(sent.at(-1)).toBe('offered:rel_last');
  });

  it('keeps events apart that happened in different app builds', async () => {
    const phone = device();
    phone.server.events = 500;
    await (await phone.start()).checkForUpdate();
    await settle();
    phone.ota.binaryVersion = '2.0+1';
    phone.server.offers = 'rel_2';

    phone.server.events = 202;
    phone.posts.length = 0;
    await (await phone.start()).checkForUpdate();
    await settle();

    expect(phone.posts.map((post) => [post.binary_version, post.events[0]!.release_id])).toEqual([
      ['1.0+1', 'rel_1'],
      ['2.0+1', 'rel_2'],
    ]);
  });

  it('has one send under way at a time', async () => {
    const phone = device();
    const client = await phone.start();
    const check = phone.fetch.getMockImplementation()!;
    let sends = 0;
    phone.fetch.mockImplementation((url, init) => {
      if (init.method !== 'POST') return check(url, init);
      sends += 1;
      return new Promise(() => undefined);
    });

    await client.sync();
    phone.server.offers = 'rel_2';
    await client.sync();
    await settle();

    expect(sends).toBe(1);
  });
});

describe('a failure in reporting never reaches an update call', () => {
  const staged = { status: 'staged' };

  it('a server that does not answer', async () => {
    const phone = device();
    const check = phone.fetch.getMockImplementation()!;
    phone.fetch.mockImplementation((url, init) =>
      init.method === 'POST' ? new Promise(() => undefined) : check(url, init),
    );

    await expect((await phone.start()).sync()).resolves.toMatchObject(staged);
  });

  it('a report file that is never read', async () => {
    const phone = device();
    phone.mocks.readReports.mockImplementation(() => new Promise(() => undefined));

    await expect((await phone.start()).sync()).resolves.toMatchObject(staged);
  });

  it('a report file that cannot be read, which is then left alone', async () => {
    const phone = device();
    phone.disk.text = 'kept';
    phone.mocks.readReports.mockImplementation(async () => Promise.reject(new Error('locked')));

    await expect((await phone.start()).sync()).resolves.toMatchObject(staged);
    await settle();

    expect(phone.disk.text).toBe('kept');
    expect(phone.posts).toEqual([]);
  });

  it('a report file that cannot be written', async () => {
    const phone = device();
    phone.mocks.writeReports.mockImplementation(async () => Promise.reject(new Error('full')));

    await expect((await phone.start()).sync()).resolves.toMatchObject(staged);
    await settle();
    await expect((await phone.start()).rollbackToPrevious()).resolves.toBe(true);
  });

  it.each(['not json', '{}', '{"version":1,"clientId":"x","queue":[{"type":1}]}'])(
    'a damaged file (%s) counts as empty',
    async (text) => {
      const phone = device();
      phone.disk.text = text;

      await (await phone.start()).sync();
      await settle();

      expect(phone.reported()).toContain('staged:rel_1');
    },
  );
});
