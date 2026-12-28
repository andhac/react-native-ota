/**
 * TurboModule spec. Codegen reads this file, so keep it to plain types.
 *
 * The JavaScript that uses this ships inside OTA bundles and can be older or newer than the native
 * half in the app, so once released, changes must only add.
 */
import type { CodegenTypes, TurboModule } from 'react-native';
import { TurboModuleRegistry } from 'react-native';

export type NativeRelease = {
  // Not `id`, which is reserved in Objective-C.
  releaseId: string;
  /** The exact text of manifest.json. */
  manifest: string;
  signature: string;
  packageUrl: string;
};

export type NativeInstallResult = {
  code: string;
  detail: string | null;
  httpStatus: number | null;
};

export type NativeInstallProgress = {
  requestId: string;
  releaseId: string;
  phase: string;
  receivedBytes: number | null;
  totalBytes: number | null;
};

export type NativeCurrentRelease = {
  running: string | null;
  pending: string | null;
  runtimeVersion: string;
  binaryVersion: string;
};

export interface Spec extends TurboModule {
  install(release: NativeRelease, requestId: string): Promise<NativeInstallResult>;
  cancelInstall(requestId: string): void;
  notifyAppReady(): Promise<boolean>;
  rollbackToEmbedded(): Promise<boolean>;
  rollbackToPrevious(): Promise<boolean>;
  /** Null when OTA is off in this app. */
  getCurrentRelease(): Promise<NativeCurrentRelease | null>;
  /** Reloads JavaScript when that would run another release; answers before it does. */
  applyUpdate(): Promise<boolean>;
  /** The text writeReports last stored, or null. */
  readReports(): Promise<string | null>;
  /** Null deletes it. False when it was not stored. */
  writeReports(text: string | null): Promise<boolean>;
  readonly onInstallProgress: CodegenTypes.EventEmitter<NativeInstallProgress>;
}

/** Null in an app built without the native module; importing the library must not crash it. */
export default TurboModuleRegistry.get<Spec>('RNOta');
