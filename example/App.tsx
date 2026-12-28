import { useCallback, useEffect, useRef, useState } from 'react';
import { Image, Pressable, ScrollView, StyleSheet, Text, View } from 'react-native';
import { OtaClient } from 'react-native-ota';
import type { CurrentRelease, InstallProgress, ReleaseOffer } from 'react-native-ota';
import { SafeAreaProvider, SafeAreaView } from 'react-native-safe-area-context';

import { OTA_CONFIG } from './src/otaConfig';
import { RELEASE_IMAGE, RELEASE_LABEL } from './src/release';

OtaClient.configure(OTA_CONFIG);

export default function App() {
  const [current, setCurrent] = useState<CurrentRelease | null>(null);
  const [offer, setOffer] = useState<ReleaseOffer | null>(null);
  const [progress, setProgress] = useState<InstallProgress | null>(null);
  const [installing, setInstalling] = useState(false);
  const [log, setLog] = useState<string[]>([]);
  const abort = useRef<AbortController | null>(null);
  const [endSection, setEndSection] = useState<(() => void) | null>(null);

  const say = useCallback((line: string) => {
    console.log(`[example] ${line}`);
    setLog((lines) => [line, ...lines].slice(0, 30));
  }, []);

  const refresh = useCallback(async () => {
    setCurrent(await OtaClient.getCurrentRelease());
  }, []);

  /** Runs one action and shows whatever it throws, so no failure is silent. */
  const run = useCallback(
    (name: string, action: () => Promise<void>) => {
      action().catch((error: unknown) => {
        const { code, message } = error as { code?: string; message?: string };
        say(`${name} failed: ${code ?? 'no code'}: ${message ?? String(error)}`);
      });
    },
    [say],
  );

  const ready = useCallback(async () => {
    say(`notifyAppReady: ${await OtaClient.notifyAppReady()}`);
    await refresh();
  }, [say, refresh]);

  // An effect runs after the first screen is on the display. A release that throws before this
  // point never confirms, and is rolled back.
  useEffect(() => {
    run('notifyAppReady', ready);
  }, [run, ready]);

  const check = async () => {
    setOffer(null);
    const found = await OtaClient.checkForUpdate();
    if (found.action === 'update') {
      setOffer(found.release);
      say(`check: update ${found.release.id}`);
    } else if (found.action === 'rollback') {
      say(`check: the server asks to roll back to ${found.toRelease}`);
    } else {
      say(`check: ${found.failure ?? 'no update'}`);
    }
    await refresh();
  };

  const install = async () => {
    if (offer === null) return;
    const controller = new AbortController();
    abort.current = controller;
    setInstalling(true);
    let phase = '';
    try {
      const result = await OtaClient.install(offer, {
        signal: controller.signal,
        onProgress: (next) => {
          setProgress(next);
          if (next.phase !== phase) {
            phase = next.phase;
            say(`phase: ${next.phase}`);
          }
        },
      });
      const http = result.httpStatus === undefined ? '' : ` (HTTP ${result.httpStatus})`;
      const detail = result.detail === undefined ? '' : `: ${result.detail}`;
      say(`install ${offer.id}: ${result.code}${http}${detail}`);
    } finally {
      abort.current = null;
      setInstalling(false);
      setProgress(null);
      await refresh();
    }
  };

  // With more than one call, to show that they share one run.
  const sync = async (calls: number, applyNow = false) => {
    const results = await Promise.all(
      Array.from({ length: calls }, () => OtaClient.sync({ applyNow })),
    );
    results.forEach((result, index) => say(`sync ${index + 1}: ${JSON.stringify(result)}`));
    await refresh();
  };

  const toggleSection = () => {
    if (endSection === null) {
      const done = OtaClient.markCriticalSection();
      setEndSection(() => done);
    } else {
      endSection();
      setEndSection(null);
    }
    say(`critical section: ${endSection === null ? 'open' : 'ended'}`);
  };

  const apply = async () => {
    say(`applyUpdate: ${await OtaClient.applyUpdate()}`);
  };

  const rollBack = async (name: string, action: () => Promise<boolean>) => {
    say(`${name}: ${(await action()) ? 'done, restart or apply' : 'nothing to change'}`);
    await refresh();
  };

  return (
    <SafeAreaProvider>
      <SafeAreaView style={styles.screen}>
        <ScrollView contentContainerStyle={styles.content}>
          <View style={styles.header}>
            <Image source={RELEASE_IMAGE} style={styles.image} />
            <Text style={styles.label}>{RELEASE_LABEL}</Text>
          </View>

          <Text style={styles.text}>
            {current === null
              ? 'OTA is off, or not asked yet'
              : `running: ${current.running ?? 'embedded'}\n` +
                `pending: ${current.pending ?? 'none'}\n` +
                `runtime: ${current.runtimeVersion}\n` +
                `binary: ${current.binaryVersion}`}
          </Text>

          <View style={styles.buttons}>
            <Button title="Check" onPress={() => run('check', check)} />
            <Button title="Sync" onPress={() => run('sync', () => sync(1))} />
            <Button title="Sync twice" onPress={() => run('sync', () => sync(2))} />
            <Button title="Sync and apply" onPress={() => run('sync', () => sync(1, true))} />
            <Button title="Apply now" onPress={() => run('apply', apply)} />
            <Button
              title={endSection === null ? 'Start critical section' : 'End critical section'}
              onPress={toggleSection}
            />
            <Button
              title={offer === null ? 'Install' : `Install ${offer.id}`}
              disabled={offer === null || installing}
              wide
              onPress={() => run('install', install)}
            />
            <Button title="Cancel" disabled={!installing} onPress={() => abort.current?.abort()} />
            <Button title="Ready" onPress={() => run('notifyAppReady', ready)} />
            <Button
              title="Roll back to previous"
              onPress={() =>
                run('rollbackToPrevious', () =>
                  rollBack('rollbackToPrevious', () => OtaClient.rollbackToPrevious()),
                )
              }
            />
            <Button
              title="Roll back to embedded"
              onPress={() =>
                run('rollbackToEmbedded', () =>
                  rollBack('rollbackToEmbedded', () => OtaClient.rollbackToEmbedded()),
                )
              }
            />
            <Button title="Show current release" onPress={() => run('current release', refresh)} />
          </View>

          {progress !== null && (
            <Text style={styles.text}>
              {progress.phase}
              {progress.receivedBytes === undefined
                ? ''
                : ` ${progress.receivedBytes} / ${progress.totalBytes ?? '?'} bytes`}
            </Text>
          )}

          {log.map((line, index) => (
            <Text key={log.length - index} style={styles.log}>
              {line}
            </Text>
          ))}
        </ScrollView>
      </SafeAreaView>
    </SafeAreaProvider>
  );
}

function Button({
  title,
  onPress,
  disabled = false,
  wide = false,
}: {
  title: string;
  onPress: () => void;
  disabled?: boolean;
  wide?: boolean;
}) {
  return (
    <Pressable
      accessibilityRole="button"
      accessibilityState={{ disabled }}
      disabled={disabled}
      onPress={onPress}
      style={[styles.button, wide && styles.wide, disabled && styles.disabled]}
    >
      <Text style={styles.buttonText}>{title}</Text>
    </Pressable>
  );
}

const styles = StyleSheet.create({
  screen: { flex: 1, backgroundColor: '#ffffff' },
  content: { padding: 16, gap: 8 },
  header: { alignItems: 'center', gap: 4 },
  image: { width: 96, height: 96 },
  label: { fontSize: 32, fontWeight: '700', color: '#111111' },
  text: { color: '#111111' },
  buttons: { flexDirection: 'row', flexWrap: 'wrap', gap: 8 },
  button: {
    flexGrow: 1,
    flexBasis: '45%',
    backgroundColor: '#1d4ed8',
    borderRadius: 6,
    padding: 10,
    alignItems: 'center',
    justifyContent: 'center',
  },
  wide: { flexBasis: '100%' },
  disabled: { backgroundColor: '#9ca3af' },
  buttonText: { color: '#ffffff', fontWeight: '600' },
  log: { color: '#374151', fontSize: 12 },
});
