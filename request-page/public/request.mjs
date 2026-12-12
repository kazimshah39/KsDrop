// EncryptedRequestLink in FileRequests.swift uses the same derivation labels and wire format.
const requestRecordPrefix = '/_ksdrop-requests-v3/';
const maxRecordBytes = 12 + 39 + 32 * 20 + 320 + 16;

async function loadRequest(fragment, account, bucket, get = fetch, clock = () => Date.now() / 1000) {
  const invalid = { kind: 'invalid' };
  const unavailable = { kind: 'unavailable' };
  if (!/^#[A-Za-z0-9_-]{21}[AQgw]$/.test(fragment)) return invalid;
  try {
    const encoded = fragment.slice(1).replace(/-/g, '+').replace(/_/g, '/');
    const secret = Uint8Array.from(atob(encoded), c => c.charCodeAt(0));
    const subtle = crypto.subtle;
    const seed = await subtle.importKey('raw', secret, 'HKDF', false, ['deriveBits', 'deriveKey']);
    const hkdf = purpose => ({ name: 'HKDF', hash: 'SHA-256', salt: new Uint8Array(),
      info: new TextEncoder().encode('ksdrop-request-v3:' + purpose) });
    const lookup = new Uint8Array(await subtle.deriveBits(hkdf('lookup'), seed, 128));
    const path = requestRecordPrefix + btoa(String.fromCharCode(...lookup)).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
    let record;
    try {
      const response = await get(path, { credentials: 'omit', cache: 'no-store', redirect: 'error',
        mode: 'same-origin', referrerPolicy: 'no-referrer', signal: AbortSignal.timeout(15_000) });
      if (!response.ok) return response.status === 404 ? invalid : unavailable;
      const reader = response.body?.getReader();
      if (!reader) return invalid;
      // Bound allocation even if the host returns the wrong object or compresses it.
      const bytes = new Uint8Array(maxRecordBytes);
      let size = 0;
      try {
        while (true) {
          const { value, done } = await reader.read();
          if (done) break;
          if (size + value.length > bytes.length) {
            await reader.cancel();
            return invalid;
          }
          bytes.set(value, size);
          size += value.length;
        }
      } finally { reader.releaseLock(); }
      if (size < 12 + 71 + 16) return invalid;
      record = bytes.subarray(0, size);
    } catch { return unavailable; }
    const key = await subtle.deriveKey(hkdf('encryption'), seed, { name: 'AES-GCM', length: 128 }, false, ['decrypt']);
    const payload = await subtle.decrypt({ name: 'AES-GCM', iv: record.subarray(0, 12) }, key, record.subarray(12));
    return parseRequest(new Uint8Array(payload), account, bucket, clock());
  } catch { return invalid; }
}

function parseRequest(bytes, account, bucket, now = Date.now() / 1000) {
  const invalid = { kind: 'invalid' };
  if (!/^[a-f0-9]{32}$/.test(account) || !/^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$/.test(bucket)) return invalid;
  try {
    const count = bytes[2];
    const titleOffset = 39 + 32 * count;
    if (bytes[0] !== 3 || bytes[1] > 11 || count < 1 || count > 20 ||
        bytes.length < titleOffset || bytes.length > titleOffset + 320) return invalid;
    const duration = [900, 3600, 86400][bytes[1] >> 2];
    const maxBytes = [10, 25, 50, 100][bytes[1] & 3] * 1_000_000;
    const created = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength).getUint32(3);
    const expiresAt = created + duration;
    if (expiresAt <= now) return { kind: 'expired' };
    const title = new TextDecoder('utf-8', { fatal: true }).decode(bytes.subarray(titleOffset));
    const hex = (slice) => Array.from(slice, byte => byte.toString(16).padStart(2, '0')).join('');
    const rawID = hex(bytes.subarray(7, 23));
    const id = [rawID.slice(0, 8), rawID.slice(8, 12), rawID.slice(12, 16), rawID.slice(16, 20), rawID.slice(20)].join('-');
    const key = hex(bytes.subarray(23, 39));
    const date = new Date(created * 1000).toISOString().replace(/[-:]/g, '').replace('.000', '');
    const query = new URLSearchParams({
      'X-Amz-Algorithm': 'AWS4-HMAC-SHA256',
      'X-Amz-Credential': key + '/' + date.slice(0, 8) + '/auto/s3/aws4_request',
      'X-Amz-Date': date,
      'X-Amz-Expires': String(duration),
      'X-Amz-SignedHeaders': 'content-type;host;if-none-match',
    });
    const base = 'https://' + account + '.r2.cloudflarestorage.com/' + bucket + '/_ksdrop-incoming/' + id;
    const slots = Array.from({ length: count }, (_, i) => {
      query.set('X-Amz-Signature', hex(bytes.subarray(39 + 32 * i, 71 + 32 * i)));
      return base + '/' + (i + 1) + '?' + query;
    });
    return { kind: 'ready', slots, title, expiresAt, maxBytes };
  } catch { return invalid; }
}

// Start at the first slot not tried in this tab. R2 is the source of truth:
// a 412 skips an occupied slot; every other failure stops without consuming it.
function requestSender(request, put = uploadFile, now = () => Date.now() / 1000) {
  let slot = 0;
  return {
    get remaining() { return request.slots.length - slot; },
    async send(files, onProgress, isCurrent = () => true) {
      let sent = 0;
      for (const file of files) {
        while (true) {
          if (!isCurrent()) return { sent, result: 'changed' };
          if (request.expiresAt <= now()) return { sent, result: 'expired' };
          if (slot >= request.slots.length) return { sent, result: 'full' };
          const result = await put(request.slots[slot], file, event => onProgress?.(sent, event));
          if (result === 'used') { slot++; continue; }
          if (result !== 'sent') return { sent, result };
          slot++;
          sent++;
          break;
        }
      }
      return { sent, result: 'sent' };
    },
  };
}

function contentDisposition(filename) {
  const encoded = Array.from(new TextEncoder().encode(filename), (byte) => {
    const character = String.fromCharCode(byte);
    if (/^[A-Za-z0-9!#$&+.^_\u0060|~-]$/.test(character)) return character;
    return '%' + byte.toString(16).toUpperCase().padStart(2, '0');
  }).join('');
  return "attachment; filename*=UTF-8''" + encoded;
}

function uploadFile(url, file, onProgress) {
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
