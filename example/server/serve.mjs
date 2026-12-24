// Serves the published releases: node server/serve.mjs [--port 8787]

import { parseArgs } from 'node:util';

import { createUpdateServer, listen } from './api.mjs';
import { releasesDirectory } from './paths.mjs';

const { values } = parseArgs({ options: { port: { type: 'string', default: '8787' } } });
const { address, port } = await listen(
  createUpdateServer({ root: releasesDirectory }),
  Number(values.port),
);
console.log(`Serving ${releasesDirectory}\nhttp://${address}:${port}  (this machine only)`);
