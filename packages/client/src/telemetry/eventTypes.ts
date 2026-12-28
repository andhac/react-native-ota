/** What a usage report can say (M8). The wire form is `ReportBatch` in `@rnota/protocol`. */
import type { ReportEventType } from '@rnota/protocol';

import type { InstallCode } from '../api/types.ts';

/** An event waiting to be sent, with the app build it happened in. */
export interface QueuedEvent {
  readonly type: ReportEventType;
  readonly releaseId: string;
  /** `Date.now()` when it happened. */
  readonly at: number;
  /** Only ever an install code: no free text, path or address can get in. */
  readonly detail: InstallCode | null;
  readonly runtimeVersion: string;
  readonly binaryVersion: string;
}

/** A batch keeps its id until the server has taken it, so that the server can ignore repeats. */
export interface QueuedBatch {
  readonly id: string;
  readonly events: readonly QueuedEvent[];
}

/** The release last seen staged: what a rollback is inferred from. */
export interface StagedRecord {
  readonly releaseId: string;
  /** What was running when it was staged. */
  readonly from: string | null;
  readonly runtimeVersion: string;
  readonly binaryVersion: string;
}
