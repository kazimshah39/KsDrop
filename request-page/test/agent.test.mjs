import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { createCipheriv, createHash, hkdfSync } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';

const read = path => readFileSync(new URL('../../' + path, import.meta.url), 'utf8');
const script = read('request-page/public/send-v1.sh');
const swift = read('Sources/KsDrop/Storage/FileRequests.swift');
const key = swift.match(/static let key = "(_ksdrop-send-[^"]+)"/)[1];
const command = swift.match(/func command\(link: URL\) -> String \{[\s\S]*?return #"""\n([\s\S]*?)\n {8}"""#/)[1]
  .split('\n').map(line => line.slice(8)).join('\n');
const origin = 'https://pub-0123456789abcdef0123456789abcdef.r2.dev';
const helper = `${origin}/${key}`;
const seed = Buffer.from(Array.from({ length: 16 }, (_, i) => i));
const link = origin + '/r#' + seed.toString('base64url');
const account = 'a'.repeat(32);
const bucket = 'private-fixture';
const page = `<meta id="request-target" name="ksdrop-target" data-account="${account}" data-bucket="${bucket}">`;
const derive = label => Buffer.from(hkdfSync('sha256', seed, Buffer.alloc(0), `ksdrop-request-v3:${label}`, 16));
const recordURL = origin + '/_ksdrop-requests-v3/' + derive('lookup').toString('base64url');
const names = ["Café's report #1.txt", '-'];
const quote = text => "'" + text.replaceAll("'", "'\\''") + "'";
const python = [process.env.KSDROP_TEST_PYTHON, '/usr/bin/python3', 'python3'].filter(Boolean).map(candidate =>
  spawnSync(candidate, ['-IB', '-c', 'import sys; from cryptography.hazmat.primitives.ciphers.aead import AESGCM; print(sys.executable)'], { encoding: 'utf8' }))
  .find(probe => probe.status === 0)?.stdout.trim();

function record(age, tamper) {
  const payload = Buffer.alloc(39 + 32 * 3, 0xab);
  payload.set([3, 0, 3]);
  payload.writeUInt32BE(Math.floor(Date.now() / 1000) - age, 3);
  const nonce = Buffer.alloc(12, 1);
  const cipher = createCipheriv('aes-128-gcm', derive('encryption'), nonce);
  const data = Buffer.concat([nonce, cipher.update(payload), cipher.final(), cipher.getAuthTag()]);
  if (tamper) data[15] ^= 1;
  return data;
}

// The actual copied shell runs against a deterministic curl transport.
const transport = `const fs = require('node:fs');
const args = process.argv.slice(2), url = args.at(-1), fixture = JSON.parse(fs.readFileSync('fixture.json'));
if (!args.includes('-T')) fs.appendFileSync('requests', url + '\\n');
if (url === fixture.helper) {
  if (fixture.helperOffline) process.exit(7);
  process.stdout.write(fs.readFileSync('helper'));
} else if (url === fixture.page || url === fixture.record) {
  if (fixture.offline) process.exit(7);
  process.stdout.write(url === fixture.page ? fixture.html : fs.readFileSync('record'));
  process.stdout.write('200');
} else if (args.includes('-T')) {
  const path = args[args.indexOf('-T') + 1];
  const attempt = fs.existsSync('puts') ? fs.readFileSync('puts', 'utf8').trim().split('\\n').length : 0;
  fs.appendFileSync('puts', JSON.stringify({ url, args, body: fs.readFileSync(path, 'utf8') }) + '\\n');
  const status = fixture.statuses[attempt];
  if (status === 'lost') process.exitCode = 56; else process.stdout.write(status || '500');
} else process.exitCode = 2;
`;

function run(backend, { files = names, statuses = ['412', '200', '200'], age = 0, tamper = false, wrongHelper = false, missingTool, offline = false, helperOffline = false } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'ksdrop-bucket-agent-'));
  try {
    const put = (name, value, mode) => writeFileSync(join(dir, name), value, mode ? { mode } : undefined);
    put('fixture.json', JSON.stringify({ helper, page: origin + '/r', html: page, record: recordURL, statuses, offline, helperOffline }));
    put('curl.cjs', transport);
    if (missingTool !== 'curl') put('curl', `#!/bin/sh\nexec ${quote(process.execPath)} ./curl.cjs "$@"\n`, 0o700);
    for (const tool of ['sh', 'openssl', 'date', 'wc', 'od', 'awk']) {
      if (tool === missingTool) continue;
      const found = spawnSync('/bin/sh', ['-c', 'command -v "$1"', '--', tool], { encoding: 'utf8' });
      assert.equal(found.status, 0);
      symlinkSync(found.stdout.trim(), join(dir, tool));
    }
    if (backend === 'node') symlinkSync(process.execPath, join(dir, 'node'));
    if (backend === 'python') put('python3', `#!/bin/sh\nexec ${quote(python)} "$@"\n`, 0o700);
    put('helper', wrongHelper ? 'printf WRONG > ran\n' : script);
    put('record', record(age, tamper));
    put(names[0], 'first body');
    put(names[1], 'second body');
    const block = command.replace('\\#(Self.key)', key).replace('\\#(RequestPage.key)', 'r').replace('\\#(quotedLink)', quote(link))
      .replace('\\#(checksum)', createHash('sha256').update(script).digest('hex')) +
      (files.length ? ' ' + files.map(quote).join(' ') : '');
    const result = spawnSync('/bin/sh', ['-c', block], { cwd: dir, encoding: 'utf8', timeout: 10_000, env: { ...process.env, PATH: dir } });
    assert.ifError(result.error);
    const lines = name => {
      try { return readFileSync(join(dir, name), 'utf8').trim().split('\n'); }
      catch (error) { if (error.code !== 'ENOENT') throw error; return []; }
    };
    assert.deepEqual(lines('ran'), []);
    return { ...result, requests: lines('requests'), puts: lines('puts').map(JSON.parse) };
  } finally { rmSync(dir, { recursive: true, force: true }); }
}

function checkBatch(result) {
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(result.requests, [helper, origin + '/r', recordURL]);
  assert.match(result.stdout, /Sent 2 of 2/);
  assert.deepEqual(result.puts.map(row => row.body), ['first body', 'first body', 'second body']);
  result.puts.forEach(({ url, args }, index) => {
    const slot = new URL(url);
    assert.equal(slot.host, account + '.r2.cloudflarestorage.com');
    assert.equal(slot.pathname, `/${bucket}/_ksdrop-incoming/abababab-abab-abab-abab-abababababab/${index + 1}`);
    assert.equal(slot.searchParams.get('X-Amz-SignedHeaders'), 'content-type;host;if-none-match');
    assert.equal(slot.searchParams.get('X-Amz-Signature'), 'ab'.repeat(32));
    assert.ok(args.includes('If-None-Match: *'));
    const disposition = args.find(arg => arg.startsWith('Content-Disposition:'));
    assert.equal(decodeURIComponent(disposition.split("''")[1]), names[index === 2 ? 1 : 0]);
  });
}

test('copied command runs the same-bucket helper and skips occupied slots with Node', () => checkBatch(run('node')));
test('same command works with Python and no Node', t => {
  if (!python) {
    assert.notEqual(process.env.KSDROP_TEST_REQUIRE_PYTHON, '1', 'Python cryptography is required for this check');
    return t.skip('No Python with cryptography');
  }
  checkBatch(run('python'));
  assert.match(run('python', { tamper: true }).stderr, /invalid or no longer available/);
});

test('an unedited copy explains how to add file paths and makes no requests', () => {
  const result = run('node', { files: [] });
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /No files specified\. Add file paths after ks_send/);
  assert.deepEqual(result.requests, []);
  assert.deepEqual(result.puts, []);
});

test('wrong helper, invalid record and missing input do not upload', () => {
  for (const [options, expected] of [[{ wrongHelper: true }, /verification failed/],
    [{ age: 901 }, /expired/], [{ tamper: true }, /invalid/], [{ files: [names[0], 'missing.txt'] }, /readable regular file/]]) {
    const result = run('node', options);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, expected);
    assert.deepEqual(result.puts, []);
  }
});

test('prerequisites and network failures stop without uploading', () => {
  for (const tool of ['curl', 'openssl']) {
    const noTool = run('node', { missingTool: tool });
    assert.notEqual(noTool.status, 0);
    assert.match(noTool.stderr, /curl and OpenSSL are required/);
    assert.deepEqual(noTool.requests, []);
  }
  for (const options of [{ helperOffline: true }, { offline: true }]) {
    const offline = run('node', options);
    assert.notEqual(offline.status, 0);
    assert.match(offline.stderr, /Check network access/);
    assert.deepEqual(offline.puts, []);
  }
});

test('lost reply does not consume another slot', () => {
  const result = run('node', { statuses: ['200', 'lost', '200'] });
  assert.notEqual(result.status, 0);
  assert.equal(result.puts.length, 2);
  assert.match(result.stderr, /check what arrived/);
});
