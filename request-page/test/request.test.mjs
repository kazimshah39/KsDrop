import assert from 'node:assert/strict';
import { createCipheriv, hkdfSync } from 'node:crypto';
import test from 'node:test';
import { readFile } from 'node:fs/promises';

// The Mac embeds this script as-is; export its helpers only in the test runner.
const source = await readFile(new URL('../public/request.mjs', import.meta.url), 'utf8');
const { contentDisposition, loadRequest, parseRequest, uploadFile, requestSender } = await import(
  'data:text/javascript;base64,' + Buffer.from(source + '\nexport { contentDisposition, loadRequest, parseRequest, uploadFile, requestSender };').toString('base64')
);
const SIGNED_AT = Date.UTC(2026, 4, 3, 0, 0, 0) / 1000;
const NOW = SIGNED_AT + 60;
const EXPIRES_AT = SIGNED_AT + 900;
const ACCOUNT = '0123456789abcdef0123456789abcdef';
const BUCKET = 'test-bucket';
const PATH = 'https://' + ACCOUNT + '.r2.cloudflarestorage.com/' + BUCKET + '/_ksdrop-incoming/12345678-1234-4abc-8def-1234567890ab';
const query = (signature) => new URLSearchParams({
  'X-Amz-Algorithm': 'AWS4-HMAC-SHA256',
  'X-Amz-Credential': 'aa'.repeat(16) + '/20260503/auto/s3/aws4_request',
  'X-Amz-Date': '20260503T000000Z',
  'X-Amz-Expires': '900',
  'X-Amz-SignedHeaders': 'content-type;host;if-none-match',
  'X-Amz-Signature': signature,
});
const URL_STRING = PATH + '/1?' + query('ab'.repeat(32));
const packet = (count = 1, title = '') => {
  const head = Buffer.alloc(39 + 32 * count);
  head[0] = 3;
  head[1] = 3;
  head[2] = count;
  head.writeUInt32BE(SIGNED_AT, 3);
  Buffer.from('1234567812344abc8def1234567890ab', 'hex').copy(head, 7);
  head.fill(0xaa, 23, 39);
  for (let slot = 0; slot < count; slot++) head.fill(0xab + slot, 39 + 32 * slot, 71 + 32 * slot);
  return Buffer.concat([head, Buffer.from(title)]);
};
const secret = Buffer.from(Array.from({ length: 16 }, (_, i) => i));
const fragment = '#' + secret.toString('base64url');
const recordPath = '/_ksdrop-requests-v3/7osSb5rtmayD_pRzEP7-VA';
function seal(payload) {
  const nonce = Buffer.alloc(12, 4);
  const key = hkdfSync('sha256', secret, Buffer.alloc(0), 'ksdrop-request-v3:encryption', 16);
  const cipher = createCipheriv('aes-128-gcm', key, nonce);
  return Buffer.concat([nonce, cipher.update(payload), cipher.final(), cipher.getAuthTag()]);
}

test('fetches only the derived path and rebuilds the signed slots', async () => {
  const title = 'Dépôt 📎 </script>';
  let reads = 0;
  const request = await loadRequest(fragment, ACCOUNT, BUCKET, async (path, options) => {
    reads++;
    assert.equal(path, recordPath);
    assert.equal(options.credentials, 'omit');
    assert.equal(options.redirect, 'error');
    assert.equal(options.cache, 'no-store');
    return new Response(seal(packet(2, title)));
  }, () => NOW);
  assert.equal(reads, 1);
  assert.deepEqual(request, {
    kind: 'ready', slots: [URL_STRING, PATH + '/2?' + query('ac'.repeat(32))], title, expiresAt: EXPIRES_AT, maxBytes: 100_000_000,
  });
  assert.equal(parseRequest(packet(20, 'a'.repeat(320)), ACCOUNT, BUCKET, NOW).slots.length, 20);
});

test('does not fetch invalid fragments; rejects missing, tampered, and oversized records', async () => {
  let reads = 0;
  for (const malformed of ['', '#invalid', fragment + '=', fragment.slice(0, -1) + 'x']) {
    assert.equal((await loadRequest(malformed, ACCOUNT, BUCKET, () => { reads++; })).kind, 'invalid');
  }
  assert.equal(reads, 0);
  const tampered = seal(packet()); tampered[12] ^= 1;
  for (const record of [tampered, packet(), new Uint8Array(2048), new Uint8Array(0)]) {
    assert.equal((await loadRequest(fragment, ACCOUNT, BUCKET, () => new Response(record), () => NOW)).kind, 'invalid');
  }
  for (const [status, kind] of [[404, 'invalid'], [500, 'unavailable']]) {
    assert.equal((await loadRequest(fragment, ACCOUNT, BUCKET, () => new Response(null, { status }))).kind, kind);
  }
  const expired = await loadRequest(fragment, ACCOUNT, BUCKET, () => new Response(seal(packet())), () => EXPIRES_AT);
  assert.equal(expired.kind, 'expired');
});

test('rejects invalid packet versions, counts, title lengths, and targets', () => {
  const version = packet(); version[0] = 2;
  const options = packet(); options[1] = 12;
  const short = packet(); short[2] = 2;
  for (const bytes of [Buffer.alloc(0), version, options, short,
    packet(0), packet(21), packet(1, Buffer.from([0xff])), packet(1, 'a'.repeat(321))]) {
    assert.equal(parseRequest(bytes, ACCOUNT, BUCKET, NOW).kind, 'invalid');
  }
  for (const bucket of ['../test', 'test%2Fother', 'test.bucket', '']) {
    assert.equal(parseRequest(packet(), ACCOUNT, bucket, NOW).kind, 'invalid');
  }
  assert.equal(parseRequest(packet(), ACCOUNT + '.other.test', BUCKET, NOW).kind, 'invalid');
});

test('uses the original signing deadline', () => {
  assert.equal(parseRequest(packet(), ACCOUNT, BUCKET, EXPIRES_AT - 1).kind, 'ready');
  assert.equal(parseRequest(packet(), ACCOUNT, BUCKET, EXPIRES_AT).kind, 'expired');
});

test('batches skip occupied slots, resume after a per-file rejection, and stop at capacity', async () => {
  const request = { expiresAt: EXPIRES_AT, slots: ['1', '2', '3'] };
  const outcomes = ['used', 'sent', 'too-large', 'sent'];
  const calls = [];
  const sender = requestSender(request, async (slot, file) => {
    calls.push([slot, file]);
    return outcomes.shift();
  }, () => NOW);
  assert.deepEqual(await sender.send(['a', 'b']), { sent: 1, result: 'too-large' });
  assert.equal(sender.remaining, 1);
  assert.deepEqual(await sender.send(['c', 'd']), { sent: 1, result: 'full' });
  assert.deepEqual(calls, [['1', 'a'], ['2', 'a'], ['3', 'b'], ['3', 'c']]);
});

test('does not try a second slot on uncertain outcome, expiry, or a changed link', async () => {
  let now = NOW;
  const request = { expiresAt: EXPIRES_AT, slots: ['1', '2'] };
  let calls = 0;
  const sender = requestSender(request, async () => { calls++; return 'network'; }, () => now);
  assert.deepEqual(await sender.send(['a', 'b']), { sent: 0, result: 'network' });
  assert.deepEqual(await sender.send(['b'], undefined, () => false), { sent: 0, result: 'changed' });
  now = EXPIRES_AT;
  assert.deepEqual(await sender.send(['b']), { sent: 0, result: 'expired' });
  assert.equal(calls, 1);
  assert.equal(sender.remaining, 2);
});

test('encodes a safe RFC 5987 filename header without changing Unicode spelling', () => {
  assert.equal(contentDisposition('résumé 😉 (final)* \'";.txt\r\n'),
    "attachment; filename*=UTF-8''r%C3%A9sum%C3%A9%20%F0%9F%98%89%20%28final%29%2A%20%27%22%3B.txt%0D%0A");
  assert.equal(contentDisposition('a/b%?.txt'), "attachment; filename*=UTF-8''a%2Fb%25%3F.txt");
  assert.equal(contentDisposition('bad\uD800.txt'), "attachment; filename*=UTF-8''bad%EF%BF%BD.txt");
});

test('sends the raw file in one conditional PUT and handles progress, used links and failures', async () => {
  let xhr;
  class FakeXHR extends EventTarget {
    upload = new EventTarget();
    headers = {};
    constructor() { super(); xhr = this; }
    open(method, url) { this.method = method; this.url = url; }
    setRequestHeader(name, value) { this.headers[name] = value; }
    send(file) { this.body = file; }
  }
  const previous = globalThis.XMLHttpRequest;
  globalThis.XMLHttpRequest = FakeXHR;
  try {
    const file = new File(['test'], 'file (test).txt');
    const progress = new Event('progress');
    let progressEvent;
    const sent = uploadFile(URL_STRING, file, (event) => { progressEvent = event; });
    xhr.upload.dispatchEvent(progress);
    assert.equal(progressEvent, progress);
    assert.equal(xhr.method, 'PUT');
    assert.equal(xhr.url, URL_STRING);
    assert.equal(xhr.body, file);
    assert.deepEqual(xhr.headers, {
      'Content-Type': 'application/octet-stream',
      'If-None-Match': '*',
      'Content-Disposition': "attachment; filename*=UTF-8''file%20%28test%29.txt",
    });
    xhr.status = 200;
    xhr.dispatchEvent(new Event('load'));
    assert.equal(await sent, 'sent');

    for (const [status, expected] of [[412, 'used'], [403, 'rejected'], [413, 'too-large'], [500, 'failed'], [0, 'network']]) {
      const result = uploadFile(URL_STRING, file);
      xhr.status = status;
      xhr.dispatchEvent(new Event('load'));
      assert.equal(await result, expected);
    }
    for (const event of ['error', 'timeout', 'abort']) {
      const result = uploadFile(URL_STRING, file);
      xhr.dispatchEvent(new Event(event));
      assert.equal(await result, 'network');
    }
  } finally {
    if (previous === undefined) delete globalThis.XMLHttpRequest;
    else globalThis.XMLHttpRequest = previous;
  }
});
