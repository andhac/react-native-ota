/**
 * The development server on this machine. A release build allows plain HTTP only to the device
 * itself: on Android run `adb reverse tcp:8787 tcp:8787` first.
 */
export const OTA_CONFIG = {
  serverUrl: 'http://127.0.0.1:8787',
  appId: 'rnota-example',
  channel: 'production',
  // Usage reports, which the test server prints. Leave it out to send nothing.
  reports: { url: 'http://127.0.0.1:8787/v1/device/events' },
} as const;
