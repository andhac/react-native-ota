/** Public JavaScript entry for `react-native-ota` (M9). See docs/JS_API.md. */
import { AppState, Platform } from 'react-native';

import { createOtaClient } from './api/client.ts';
import NativeRNOta from './native/NativeRNOta.ts';

export type { DeviceUpdateResponse, ReleaseOffer } from '@rnota/protocol';
export type { OtaClient as OtaClientApi } from './api/client.ts';
export * from './api/types.ts';

export const VERSION = '0.0.0' as const;

export const OtaClient = createOtaClient({
  native: NativeRNOta ?? null,
  platform: Platform.OS,
  fetch: (url, init) => fetch(url, init),
  appState: AppState,
});
