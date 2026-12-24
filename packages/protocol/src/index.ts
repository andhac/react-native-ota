/**
 * Shared protocol types for react-native-ota.
 *
 * Types only. The device validates manifests natively (see
 * packages/client/docs/BUNDLE_VERIFIER.md and packages/protocol/fixtures/manifest).
 */

export interface ManifestFile {
  /** SHA-256, 64 hex characters. */
  readonly sha256: string;
  /** Bytes, from 1 to `Number.MAX_SAFE_INTEGER`. */
  readonly size: number;
}

export interface ManifestAsset extends ManifestFile {
  /**
   * Relative `/` separated path: under `assets/`, or a file directly in `raw/` or
   * `drawable-<density>/`. See BUNDLE_VERIFIER.md, "Asset paths".
   */
  readonly path: string;
}

/** Signed update manifest (v1). The signature covers its canonical JSON form. */
export interface ManifestV1 {
  readonly schemaVersion: 1;
  /** `[A-Za-z0-9][A-Za-z0-9._-]{0,63}`; also the slot name on the device. */
  readonly releaseId: string;
  /** Publishing order, higher is newer. From 1 to `Number.MAX_SAFE_INTEGER`. */
  readonly sequence: number;
  readonly runtimeVersion: string;
  /** The whole download. */
  readonly package: ManifestFile;
  readonly bundle: ManifestFile & { readonly file: 'bundle.hbc' };
  readonly assets?: readonly ManifestAsset[];
}

/** Device check request query parameters (Device API). */
export interface DeviceUpdateRequest {
  /** Placeholder — schema defined in later milestones. */
  readonly _placeholder?: true;
}

/** A release the server offers to this device. */
export interface ReleaseOffer {
  /** Must equal the manifest's signed `releaseId`. */
  readonly id: string;
  readonly runtime_version: string;
  readonly mandatory: boolean;
  readonly install_mode: 'IMMEDIATE' | 'ON_NEXT_RESTART' | 'ON_NEXT_RESUME';
  /** Its size and hash come from the signed manifest, not from the response. */
  readonly package: { readonly url: string };
  /**
   * The exact text of manifest.json. A string so that it reaches native code unchanged;
   * re-serializing a parsed object can change a number and break the signature.
   */
  readonly manifest: string;
  /** Base64 Ed25519 signature. */
  readonly signature: string;
}

/** Device check response (ARCHITECTURE.md §9). */
export type DeviceUpdateResponse =
  | { readonly action: 'none' }
  | { readonly action: 'rollback'; readonly to_release: string }
  | { readonly action: 'update'; readonly release: ReleaseOffer };

/** Metadata about the release currently running on a device. */
export interface ReleaseInfo {
  /** Placeholder — schema defined in later milestones. */
  readonly _placeholder?: true;
}
