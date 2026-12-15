// Concatenated after the browser's request.mjs by build-agent-runner.mjs.
const { spawnSync } = require('node:child_process');
const { webcrypto: crypto } = require('node:crypto');
const targetPattern = /<meta id="request-target" name="ksdrop-target" data-account="([a-f0-9]{32})" data-bucket="([a-z0-9][a-z0-9-]{1,61}[a-z0-9])">/;

function getSmall(url, limit) {
  const result = spawnSync('curl', ['-qs', '--proto', '=https', '--max-time', '15', '--max-filesize', String(limit),
    '-w', '%{http_code}', url], { maxBuffer: limit + 3, stdio: ['ignore', 'pipe', 'ignore'] });
  if (result.status !== 0 || result.stdout.length < 3) throw new Error('Couldn’t load the request. Check network access and try again.');
  const status = Number(result.stdout.subarray(-3).toString());
  if (status !== 200 && status !== 404) throw new Error('Couldn’t load the request. Check network access and try again.');
  return new Response(result.stdout.subarray(0, -3), { status });
}

async function resolve() {
  const match = /^https:\/\/([a-z0-9.-]+\.[a-z][a-z0-9-]*)\/r(#[A-Za-z0-9_-]{21}[AQgw])$/.exec(process.argv[2]);
  if (!match || match[0] !== process.argv[2]) throw new Error('Use the full KsDrop request link, including the part after #.');
  const [, host, fragment] = match;
  const origin = 'https://' + host;
  const page = getSmall(origin + '/r', 64 * 1024);
  const target = page.ok && targetPattern.exec(await page.text());
  if (!target) throw new Error('The upload page is missing or invalid. Ask the requester to check File Requests setup.');
  const result = await loadRequest(fragment, target[1], target[2], path => getSmall(origin + path, maxRecordBytes));
  if (result.kind === 'expired') throw new Error('The request expired. Ask for a new link.');
  if (result.kind === 'unavailable') throw new Error('Couldn’t load the request. Check network access and try again.');
  if (result.kind !== 'ready') throw new Error('The request link is invalid or no longer available. Ask for a new one.');
  console.log(`${result.expiresAt} ${result.maxBytes} ${result.slots.length}\n${result.slots.join('\n')}`);
}

resolve().catch(error => {
  console.error(`KsDrop: ${error.message}`);
  process.exitCode = 1;
});
