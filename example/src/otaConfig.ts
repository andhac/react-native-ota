/**
 * The development server on this machine. A release build allows plain HTTP only to the device
 * itself: on Android run `adb reverse tcp:8787 tcp:8787` first.
 */
export const OTA_CONFIG = {
  serverUrl: 'http://127.0.0.1:8787',
  appId: 'rnota-example',
  channel: 'production',
} as const;
