/** What the report file holds, and the changes to it. No I/O. */
import type { ReportEventType } from '@rnota/protocol';

import { INSTALL_CODES } from '../api/types.ts';
import type { QueuedBatch, QueuedEvent, StagedRecord } from './eventTypes.ts';

export const MAX_QUEUED_EVENTS = 100;
const MAX_REMEMBERED = 200;

export interface ReportState {
  readonly version: 1;
  /** Random, and derived from nothing about the device. */
  readonly clientId: string;
  queue: QueuedEvent[];
  batch: QueuedBatch | null;
  /** `type:releaseId` of what has been recorded, so that each is reported once. */
  seen: string[];
  staged: StagedRecord | null;
}

/** A random UUID. It only has to be unlikely to repeat, not hard to guess. */
export function randomId(): string {
  return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, (slot) => {
    const digit = Math.floor(Math.random() * 16);
    return (slot === 'x' ? digit : (digit % 4) + 8).toString(16);
  });
}

export function freshState(): ReportState {
  return { version: 1, clientId: randomId(), queue: [], batch: null, seen: [], staged: null };
}

type Json = Record<string, unknown>;

const isObject = (value: unknown): value is Json =>
  typeof value === 'object' && value !== null && !Array.isArray(value);
const isText = (value: unknown): value is string => typeof value === 'string';

function isEvent(value: unknown): value is QueuedEvent {
  return (
    isObject(value) &&
    isText(value['type']) &&
    isText(value['releaseId']) &&
    typeof value['at'] === 'number' &&
    (value['detail'] === null || INSTALL_CODES.some((code) => code === value['detail'])) &&
    isText(value['runtimeVersion']) &&
    isText(value['binaryVersion'])
  );
}

const isEvents = (value: unknown): value is QueuedEvent[] =>
  Array.isArray(value) && value.every(isEvent);

function isBatch(value: unknown): value is QueuedBatch | null {
  return value === null || (isObject(value) && isText(value['id']) && isEvents(value['events']));
}

function isStaged(value: unknown): value is StagedRecord | null {
  if (value === null) return true;
  return (
    isObject(value) &&
    isText(value['releaseId']) &&
    (value['from'] === null || isText(value['from'])) &&
    isText(value['runtimeVersion']) &&
    isText(value['binaryVersion'])
  );
}

/** Null for anything this code did not write: the file then counts as empty. */
export function parseState(text: string): ReportState | null {
  let value: unknown;
  try {
    value = JSON.parse(text);
  } catch {
    return null;
  }
  if (!isObject(value)) return null;
  const { version, clientId, queue, batch, seen, staged } = value;
  if (version !== 1 || !isText(clientId) || !isEvents(queue) || !isBatch(batch)) return null;
  if (!Array.isArray(seen) || !seen.every(isText) || !isStaged(staged)) return null;
  return { version, clientId, queue, batch, seen, staged };
}

/** False when this type was already recorded for this release. */
export function addEvent(state: ReportState, event: QueuedEvent): boolean {
  const key = `${event.type satisfies ReportEventType}:${event.releaseId}`;
  if (state.seen.includes(key)) return false;
  state.seen = [...state.seen, key].slice(-MAX_REMEMBERED);
  state.queue.push(event);
  // The oldest go first, and those are in the batch that could not be sent.
  let excess = (state.batch?.events.length ?? 0) + state.queue.length - MAX_QUEUED_EVENTS;
  if (excess > 0 && state.batch !== null) {
    const events = state.batch.events.slice(excess);
    excess -= state.batch.events.length - events.length;
    state.batch = events.length > 0 ? { id: state.batch.id, events } : null;
  }
  if (excess > 0) state.queue.splice(0, excess);
  return true;
}

/** The batch to send, made from the oldest events of one app build. Null when nothing waits. */
export function nextBatch(state: ReportState): QueuedBatch | null {
  if (state.batch !== null) return state.batch;
  const first = state.queue[0];
  if (first === undefined) return null;
  const end = state.queue.findIndex(
    (event) =>
      event.runtimeVersion !== first.runtimeVersion || event.binaryVersion !== first.binaryVersion,
  );
  state.batch = {
    id: randomId(),
    events: state.queue.splice(0, end < 0 ? state.queue.length : end),
  };
  return state.batch;
}
