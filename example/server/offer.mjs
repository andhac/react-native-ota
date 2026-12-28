// What the server offers from now on; it need not be restarted.
//
//   node server/offer.mjs latest | none | <release id> | rollback <release id>
//                         [--bad-signature] [--bytes-per-second N] [--mandatory]
//                         [--install-mode IMMEDIATE | ON_NEXT_RESTART | ON_NEXT_RESUME]
//   node server/offer.mjs list

import { parseArgs } from 'node:util';

import { releasesDirectory } from './paths.mjs';
import { listReleases, PLATFORMS, readOffer, writeOffer } from './releases.mjs';

const { values, positionals } = parseArgs({
  allowPositionals: true,
  options: {
    'bad-signature': { type: 'boolean', default: false },
    'bytes-per-second': { type: 'string', default: '0' },
    mandatory: { type: 'boolean', default: false },
    'install-mode': { type: 'string', default: 'ON_NEXT_RESTART' },
  },
});
const [what, target] = positionals;
const releases = PLATFORMS.flatMap((platform) => listReleases(releasesDirectory, platform));
const known = (id) => releases.some((release) => release.id === id);

if (what === undefined || what === 'list') {
  for (const { platform, runtimeVersion, id } of releases) {
    console.log(`${platform}  runtime ${runtimeVersion}  ${id}`);
  }
  console.log(`offer: ${JSON.stringify(readOffer(releasesDirectory))}`);
} else {
  const bytesPerSecond = Number(values['bytes-per-second']);
  if (!Number.isInteger(bytesPerSecond) || bytesPerSecond < 0) {
    throw new Error('--bytes-per-second takes a whole number, 0 for full speed');
  }
  const installMode = values['install-mode'];
  if (!['IMMEDIATE', 'ON_NEXT_RESTART', 'ON_NEXT_RESUME'].includes(installMode)) {
    throw new Error('--install-mode takes IMMEDIATE, ON_NEXT_RESTART or ON_NEXT_RESUME');
  }
  const offer = {
    offer: what,
    badSignature: values['bad-signature'],
    bytesPerSecond,
    mandatory: values.mandatory,
    installMode,
  };
  if (what === 'rollback') {
    if (!target) throw new Error('rollback needs the release id to go back to');
    offer.toRelease = target;
  } else if (what !== 'latest' && what !== 'none' && !known(what)) {
    throw new Error(`no release ${what}: see node server/offer.mjs list`);
  }
  writeOffer(releasesDirectory, offer);
  console.log(`offer: ${JSON.stringify(readOffer(releasesDirectory))}`);
}
