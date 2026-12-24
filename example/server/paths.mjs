import { realpathSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

export const exampleDirectory = fileURLToPath(new URL('..', import.meta.url));
export const keysDirectory = path.join(exampleDirectory, '.dev-keys');
/** Published releases, the sequence counter and what the server offers. Git ignores it. */
export const releasesDirectory = path.join(exampleDirectory, 'releases');

/** Whether the module was run, not imported. */
export function isMain(url) {
  return process.argv[1] !== undefined && realpathSync(process.argv[1]) === fileURLToPath(url);
}
