import type { ReleaseOffer } from '@rnota/protocol';

import type { CheckResult } from './types.ts';

const INSTALL_MODES = ['IMMEDIATE', 'ON_NEXT_RESTART', 'ON_NEXT_RESUME'] as const;

const malformed: CheckResult = { action: 'none', failure: 'MALFORMED_RESPONSE' };

function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function isText(value: unknown): value is string {
  return typeof value === 'string' && value !== '';
}

/** `manifest` leaves here as the exact string the server's JSON holds; it is never re-encoded. */
function parseRelease(value: unknown): ReleaseOffer | null {
  if (!isObject(value) || !isObject(value['package'])) return null;
  const { id, runtime_version, mandatory, install_mode, manifest, signature } = value;
  const url = value['package']['url'];
  const mode = INSTALL_MODES.find((known) => known === install_mode);
  if (!isText(id) || !isText(runtime_version) || !isText(manifest) || !isText(signature)) {
    return null;
  }
  if (!isText(url) || typeof mandatory !== 'boolean' || mode === undefined) return null;
  return {
    id,
    runtime_version,
    mandatory,
    install_mode: mode,
    package: { url },
    manifest,
    signature,
  };
}

/** The body of `GET /v1/device/update`. Anything unexpected is no update. */
export function parseCheckResponse(body: string): CheckResult {
  let response: unknown;
  try {
    response = JSON.parse(body);
  } catch {
    return malformed;
  }
  if (!isObject(response)) return malformed;
  switch (response['action']) {
    case 'none':
      return { action: 'none' };
    case 'rollback': {
      const target = response['to_release'];
      return isText(target) ? { action: 'rollback', toRelease: target } : malformed;
    }
    case 'update': {
      const release = parseRelease(response['release']);
      return release ? { action: 'update', release } : malformed;
    }
    default:
      return malformed;
  }
}
