import assert from 'node:assert/strict';
import test from 'node:test';
import { contentDisposition, parseRequest, uploadFile } from '../public/request.mjs';

const SIGNED_AT = Date.UTC(2026, 4, 3, 0, 0, 0) / 1000;
const NOW = SIGNED_AT + 60;
const EXPIRES_AT = SIGNED_AT + 900;
const PATH = 'https://0123456789abcdef0123456789abcdef.r2.cloudflarestorage.com/test-bucket/_ksdrop-incoming/12345678-1234-4abc-8def-1234567890ab';
const QUERY = new URLSearchParams({
  'X-Amz-Algorithm': 'AWS4-HMAC-SHA256',
  'X-Amz-Credential': 'example/20260503/auto/s3/aws4_request',
  'X-Amz-Date': '20260503T000000Z',
  'X-Amz-Expires': '900',
  'X-Amz-SignedHeaders': 'content-type;host;if-none-match',
  'X-Amz-Signature': 'ab'.repeat(32),
}).toString();
const URL_STRING = PATH + '?' + QUERY;
const payload = { v: 1, url: URL_STRING, expiresAt: EXPIRES_AT, maxBytes: 100_000_000 };
const fragment = (obj) => '#' + Buffer.from(JSON.stringify(obj)).toString('base64url');
const parse = (overrides) => parseRequest(fragment({ ...payload, ...overrides }), NOW);

test('decodes v1 UTF-8 and returns the original signed URL byte for byte', () => {
  const url = URL_STRING.replaceAll('%2F', '%2f') + '&X-Amz-Content-Sha256=UNSIGNED-PAYLOAD&x-id=PutObject&X-Amz-Security-Token=abc%2B%2F%3D';
  const title = 'Dépôt 📎';
  assert.deepEqual(parse({ title, url }), { kind: 'ready', url, title, expiresAt: EXPIRES_AT, maxBytes: 100_000_000 });
  assert.equal(parse({}).title, '');
  assert.equal(parse({ title: '' }).title, '');
});

test('rejects malformed, oversized, or non-canonical fragments and fields', () => {
  const valid = fragment(payload);
  for (const hash of ['', valid.slice(1), valid + '=', '#A', '#AB', '#_' + 'a'.repeat(8192), '#77', '#_w', fragment('not an object')]) {
    assert.equal(parseRequest(hash, NOW).kind, 'invalid');
  }
  for (const bad of [
    { v: 2 }, { v: '1' }, { title: null }, { title: 'a'.repeat(513) }, { expiresAt: -1 },
    { expiresAt: String(EXPIRES_AT) }, { expiresAt: EXPIRES_AT + 0.5 }, { maxBytes: 0 },
    { maxBytes: 100_000_001 }, { maxBytes: '1' }, { maxBytes: 1.1 }, { url: null },
    { url: URL_STRING + 'x'.repeat(4096) },
  ]) {
    assert.equal(parse(bad).kind, 'invalid', JSON.stringify(bad).slice(0, 100));
  }
});

test('rejects alternate destinations and non-canonical raw paths', () => {
  for (const url of [
    URL_STRING.replace('https://', 'http://'), URL_STRING.replace('https://', 'https://@'),
    URL_STRING.replace('https://', 'https://user:pass@'), URL_STRING.replace('.com/', '.com:443/'),
    URL_STRING.replace('.com/', '.com.evil.test/'), URL_STRING.replace('.com/', '.com./'),
    URL_STRING.replace('0123', '%30123'), URL_STRING.replace('0123456', 'F123456'),
    URL_STRING.replace('test-bucket', 'invalid.bucket'), URL_STRING.replace('test-bucket', 'test-bucket/..'),
    URL_STRING.replace('test-bucket/', 'test-bucket%2F'), URL_STRING.replace('test-bucket/', 'test-bucket\\'),
    URL_STRING.replace('_ksdrop-incoming', 'incoming'), URL_STRING.replace('4abc', '4aBC'),
    URL_STRING + '#', URL_STRING + '\n', URL_STRING + '#inner',
  ]) {
    assert.equal(parse({ url }).kind, 'invalid', url);
  }
});

test('checks SigV4 parameters, rejecting duplicates, unexpected operations and missing bindings', () => {
  for (const query of [
    '', QUERY + '&X-Amz-Expires=900', QUERY + '&uploadId=123', QUERY + '&x-id=GetObject',
    QUERY + '&X-Amz-Security-Token=%ZZ', QUERY + '&X-Amz-Security-Token=abc%0A',
    QUERY.replace('AWS4-HMAC-SHA256', 'other'), QUERY.replace('T000000Z', 'T999999Z'),
    QUERY.replaceAll('20260503', '20260231'), QUERY.replace('example%2F20260503', 'example%2F20260504'),
    QUERY.replace('Expires=900', 'Expires=604801'), QUERY.replace('Expires=900', 'Expires=0'),
    QUERY.replace('content-type%3Bhost%3Bif-none-match', 'content-type%3Bhost'),
    QUERY.replace('content-type%3Bhost%3Bif-none-match', 'content-type%3Bif-none-match'),
    QUERY.replace('content-type%3Bhost%3Bif-none-match', 'host%3Bif-none-match'),
    QUERY.replace('if-none-match', 'host'), QUERY.replace('if-none-match', 'x-if-none-match'),
    QUERY.replace('Signature=ab', 'Signature=nonce'),
  ]) {
    assert.equal(parse({ url: PATH + '?' + query }).kind, 'invalid', query);
  }
});

test('expires at the earlier of the payload deadline and the signed URL deadline', () => {
  assert.equal(parse({ expiresAt: NOW }).kind, 'expired');
  assert.equal(parse({ expiresAt: NOW + 1 }).expiresAt, NOW + 1);
  assert.equal(parse({ expiresAt: EXPIRES_AT + 100 }).expiresAt, EXPIRES_AT);
  assert.equal(parse({ url: URL_STRING.replace('Expires=900', 'Expires=60') }).kind, 'expired');
  assert.equal(parseRequest(fragment(payload), EXPIRES_AT).kind, 'expired');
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
