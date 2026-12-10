const MAX_PAYLOAD_LENGTH = 8192;
const MAX_URL_LENGTH = 4096;
const MAX_TITLE_LENGTH = 512;
const MAX_BYTES = 100_000_000;
const MAX_PRESIGN_SECONDS = 604_800;

// Match the raw URL before parsing. The browser would normalize default ports,
// encoded hostnames, backslashes and dot segments, which aren't part of this contract.
const R2_URL = /^https:\/\/[0-9a-f]{32}\.r2\.cloudflarestorage\.com\/[a-z0-9][a-z0-9-]{1,61}[a-z0-9]\/_ksdrop-incoming\/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\?([^#]+)$/;
const QUERY_KEYS = new Set([
  'X-Amz-Algorithm', 'X-Amz-Credential', 'X-Amz-Date', 'X-Amz-Expires',
  'X-Amz-SignedHeaders', 'X-Amz-Signature', 'X-Amz-Security-Token',
  'X-Amz-Content-Sha256', 'x-id',
]);
const REQUIRED_HEADERS = ['host', 'content-type', 'if-none-match'];

function signatureExpiry(rawUrl) {
  if (typeof rawUrl !== 'string' || rawUrl.length > MAX_URL_LENGTH || /[^\x21-\x7e]/.test(rawUrl)) return;
  const match = R2_URL.exec(rawUrl);
  if (!match) return;

  const query = new Map();
  for (const part of match[1].split('&')) {
    const separator = part.indexOf('=');
    if (separator < 1) return;
    const key = part.slice(0, separator);
    if (!QUERY_KEYS.has(key) || query.has(key)) return;
    const value = decodeURIComponent(part.slice(separator + 1));
    if (/[^\x21-\x7e]/.test(value)) return;
    query.set(key, value);
  }

  if (query.get('X-Amz-Algorithm') !== 'AWS4-HMAC-SHA256') return;
  const date = query.get('X-Amz-Date') ?? '';
  const timestamp = /^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z$/.exec(date);
  if (!timestamp) return;
  const [, year, month, day, hour, minute, second] = timestamp;
  const isoDate = year + '-' + month + '-' + day + 'T' + hour + ':' + minute + ':' + second + '.000Z';
  const signedAt = new Date(isoDate);
  if (!Number.isFinite(signedAt.getTime()) || signedAt.toISOString() !== isoDate) return;

  const credential = query.get('X-Amz-Credential') ?? '';
  const scope = /^[A-Za-z0-9_-]{1,128}\/(\d{8})\/[a-z0-9-]{1,32}\/s3\/aws4_request$/.exec(credential);
  if (!scope || scope[1] !== date.slice(0, 8)) return;
  const ttl = query.get('X-Amz-Expires') ?? '';
  if (!/^[1-9]\d{0,5}$/.test(ttl) || Number(ttl) > MAX_PRESIGN_SECONDS) return;
  if (!/^[a-f0-9]{64}$/.test(query.get('X-Amz-Signature') ?? '')) return;

  const headers = (query.get('X-Amz-SignedHeaders') ?? '').split(';');
  if (headers.some((name) => !/^[a-z0-9-]+$/.test(name)) || new Set(headers).size !== headers.length) return;
  if (!REQUIRED_HEADERS.every((name) => headers.includes(name))) return;
  if (query.has('X-Amz-Security-Token') && !/^[A-Za-z0-9+/=_-]+$/.test(query.get('X-Amz-Security-Token'))) return;
  if (query.has('X-Amz-Content-Sha256') && query.get('X-Amz-Content-Sha256') !== 'UNSIGNED-PAYLOAD') return;
  if (query.has('x-id') && query.get('x-id') !== 'PutObject') return;

  return signedAt.getTime() / 1000 + Number(ttl);
}

export function parseRequest(fragment, now = Date.now() / 1000) {
  if (typeof fragment !== 'string' || fragment.length > MAX_PAYLOAD_LENGTH + 1 || !/^#[A-Za-z0-9_-]+$/.test(fragment)) {
    return { kind: 'invalid' };
  }
  try {
    const base64 = fragment.slice(1).replace(/-/g, '+').replace(/_/g, '/');
    const binary = atob(base64);
    if (btoa(binary).replace(/=+$/, '') !== base64) return { kind: 'invalid' };
    const bytes = Uint8Array.from(binary, (character) => character.charCodeAt(0));
    const payload = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(bytes));
    if (!payload || typeof payload !== 'object' || Array.isArray(payload)) return { kind: 'invalid' };
    const { v, url, expiresAt, maxBytes, title = '' } = payload;
    if (v !== 1 || typeof title !== 'string' || title.length > MAX_TITLE_LENGTH ||
        !Number.isSafeInteger(expiresAt) || expiresAt <= 0 ||
        !Number.isSafeInteger(maxBytes) || maxBytes < 1 || maxBytes > MAX_BYTES) {
      return { kind: 'invalid' };
    }
    const signedUntil = signatureExpiry(url);
    if (signedUntil === undefined) return { kind: 'invalid' };
    const deadline = Math.min(expiresAt, signedUntil);
    if (deadline <= now) return { kind: 'expired' };
    return { kind: 'ready', url, expiresAt: deadline, maxBytes, title };
  } catch {
    return { kind: 'invalid' };
  }
}

export function contentDisposition(filename) {
  const encoded = Array.from(new TextEncoder().encode(filename), (byte) => {
    const character = String.fromCharCode(byte);
    if (/^[A-Za-z0-9!#$&+.^_\u0060|~-]$/.test(character)) return character;
    return '%' + byte.toString(16).toUpperCase().padStart(2, '0');
  }).join('');
  return "attachment; filename*=UTF-8''" + encoded;
}

export function uploadFile(url, file, onProgress) {
  return new Promise((resolve) => {
    try {
      const xhr = new XMLHttpRequest();
      if (onProgress) xhr.upload.addEventListener('progress', onProgress);
      xhr.addEventListener('load', () => {
        if (xhr.status >= 200 && xhr.status < 300) resolve('sent');
        else if (xhr.status === 412) resolve('used');
        else if (xhr.status === 401 || xhr.status === 403) resolve('rejected');
        else if (xhr.status === 413) resolve('too-large');
        else if (xhr.status === 0) resolve('network');
        else resolve('failed');
      });
      for (const event of ['error', 'timeout', 'abort']) {
        xhr.addEventListener(event, () => resolve('network'));
      }
      xhr.open('PUT', url);
      xhr.timeout = 30 * 60 * 1000;
      xhr.setRequestHeader('Content-Type', 'application/octet-stream');
      xhr.setRequestHeader('If-None-Match', '*');
      xhr.setRequestHeader('Content-Disposition', contentDisposition(file.name));
      xhr.send(file);
    } catch {
      resolve('network');
    }
  });
}
