#!/bin/sh
# KsDrop sender. Generated as a single file by scripts/build-agent-runner.mjs.
set -f
LC_ALL=C
export LC_ALL
unset NODE_OPTIONS NODE_PATH
fail() { printf 'KsDrop: %s\n' "$*" >&2; exit 1; }
[ "$#" -ge 2 ] || fail 'Pass a request link and one or more file paths.'
[ "$#" -le 21 ] || fail 'Pass at most 20 files.'
command -v curl >/dev/null 2>&1 || fail 'curl is required.'

resolve_request() {
    if command -v node >/dev/null 2>&1 && node -e 'if (typeof Response !== "function" || !require("node:crypto").webcrypto?.subtle) process.exit(1)' >/dev/null 2>&1; then
        node --input-type=commonjs - "$1" <<'KSDROP_NODE'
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
KSDROP_NODE
        return
    fi
    for python in /usr/bin/python3 python3; do
        command -v "$python" >/dev/null 2>&1 || continue
        if "$python" -IB -c 'from cryptography.hazmat.primitives.ciphers.aead import AESGCM; from cryptography.hazmat.primitives.kdf.hkdf import HKDF' >/dev/null 2>&1; then
            "$python" -IB - "$1" <<'KSDROP_PYTHON'
"""Read the v3 request record using only Python and existing PyCA cryptography."""
import base64
from datetime import datetime, timezone
import re
import subprocess
import sys
import time
from urllib.parse import quote, urlencode

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

RECORD_PREFIX = '/_ksdrop-requests-v3/'
MAX_RECORD = 12 + 39 + 32 * 20 + 320 + 16
TARGET = rb'<meta id="request-target" name="ksdrop-target" data-account="([a-f0-9]{32})" data-bucket="([a-z0-9][a-z0-9-]{1,61}[a-z0-9])">'
INVALID = 'The request link is invalid or no longer available. Ask for a new one.'
UNAVAILABLE = 'Couldn’t load the request. Check network access and try again.'


def get_small(url, limit):
    # Bound the output even if an older curl can't limit an unknown-length body.
    with subprocess.Popen(['curl', '-qs', '--proto', '=https', '--max-time', '15',
                           '--max-filesize', str(limit), '-w', '%{http_code}', url],
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL) as proc:
        data = proc.stdout.read(limit + 4)
        if len(data) > limit + 3:
            proc.kill()
            raise ValueError(UNAVAILABLE)
        if proc.wait() != 0 or data[-3:] not in (b'200', b'404'):
            raise ValueError(UNAVAILABLE)
        return data[:-3] if data[-3:] == b'200' else None


def resolve(link):
    match = re.fullmatch(r'https://([a-z0-9.-]+\.[a-z][a-z0-9-]*)/r#([A-Za-z0-9_-]{21}[AQgw])', link)
    if not match:
        raise ValueError('Use the full KsDrop request link, including the part after #.')
    host, fragment = match.groups()
    origin = 'https://' + host
    page = get_small(origin + '/r', 64 * 1024)
    target = page is not None and re.search(TARGET, page)
    if not target:
        raise ValueError('The upload page is missing or invalid. Ask the requester to check File Requests setup.')
    account, bucket = (part.decode('ascii') for part in target.groups())
    secret = base64.urlsafe_b64decode(fragment + '==')

    def derive(label):
        return HKDF(algorithm=hashes.SHA256(), length=16, salt=None,
                    info=b'ksdrop-request-v3:' + label).derive(secret)

    lookup = base64.urlsafe_b64encode(derive(b'lookup')).rstrip(b'=').decode('ascii')
    record = get_small(origin + RECORD_PREFIX + lookup, MAX_RECORD)
    if record is None or len(record) < 12 + 71 + 16:
        raise ValueError(INVALID)
    try:
        payload = AESGCM(derive(b'encryption')).decrypt(record[:12], record[12:], None)
    except InvalidTag:
        raise ValueError(INVALID) from None
    # Wire format is defined by EncryptedRequestLink and mirrored in request.mjs.
    if len(payload) < 71 or payload[0] != 3 or payload[1] > 11 or not 1 <= payload[2] <= 20:
        raise ValueError(INVALID)
    options, count = payload[1:3]
    title_offset = 39 + 32 * count
    if not title_offset <= len(payload) <= title_offset + 320:
        raise ValueError(INVALID)
    duration = (900, 3600, 86400)[options >> 2]
    expires = int.from_bytes(payload[3:7], 'big') + duration
    if expires <= time.time():
        raise ValueError('The request expired. Ask for a new link.')
    try:
        payload[title_offset:].decode('utf-8')
    except UnicodeError:
        raise ValueError(INVALID) from None
    date = datetime.fromtimestamp(expires - duration, timezone.utc).strftime('%Y%m%dT%H%M%SZ')
    request_id = payload[7:23].hex()
    request_id = '-'.join(request_id[a:b] for a, b in ((0, 8), (8, 12), (12, 16), (16, 20), (20, 32)))
    base = f'https://{account}.r2.cloudflarestorage.com/{bucket}/_ksdrop-incoming/{request_id}'
    query = {'X-Amz-Algorithm': 'AWS4-HMAC-SHA256',
             'X-Amz-Credential': f'{payload[23:39].hex()}/{date[:8]}/auto/s3/aws4_request',
             'X-Amz-Date': date, 'X-Amz-Expires': duration,
             'X-Amz-SignedHeaders': 'content-type;host;if-none-match'}
    limit = (10, 25, 50, 100)[options & 3] * 1_000_000
    print(expires, limit, count)
    for i in range(count):
        query['X-Amz-Signature'] = payload[39 + 32 * i:71 + 32 * i].hex()
        print(f'{base}/{i + 1}?{urlencode(query, quote_via=quote)}')


try:
    resolve(sys.argv[1])
except (ValueError, OSError) as error:
    print(f'KsDrop: {error}' if isinstance(error, ValueError) else f'KsDrop: {UNAVAILABLE}', file=sys.stderr)
    sys.exit(1)
KSDROP_PYTHON
            return
        fi
    done
    fail 'Use the link in a browser, or run this command on a machine with Node.js 18+ or Python 3 with cryptography already available.'
}

link=$1
shift
resolved=$(resolve_request "$link") || exit 1
nl='
'
IFS=' ' read -r expires limit count <<EOF
${resolved%%"$nl"*}
EOF
slots=${resolved#*"$nl"}
[ "$#" -le "$count" ] || fail "This request has $count file slot(s). Pass fewer files."
# Check the whole batch before the first write; upload only readable regular files.
index=0
for file do
    index=$((index + 1))
    [ -f "$file" ] && [ -r "$file" ] || fail "File $index isn’t a readable regular file."
    bytes=$(wc -c < "$file") || fail "Couldn’t read file $index."
    [ "$bytes" -gt 0 ] || fail "File $index is empty."
    [ "$bytes" -le "$limit" ] || fail "File $index exceeds the $(($limit / 1000000)) MB request limit."
done

sent=0
for file do
    name=$(printf '%s' "${file##*/}" | od -An -v -tx1 | awk '{for (i=1; i<=NF; i++) printf "%%%s", $i}')
    # Prevent curl from treating a relative path of '-' as stdin or '.' as a stream.
    case "$file" in /*) ;; *) file=./$file ;; esac
    while :; do
        now=$(date +%s) || fail 'Couldn’t check the request deadline.'
        [ "$now" -lt "$expires" ] || fail 'The request expired. Ask for a new link.'
        [ -n "$slots" ] || fail 'All slots are used. Ask for a new request for the remaining files.'
        slot=${slots%%"$nl"*}
        if [ "$slot" = "$slots" ]; then slots=; else slots=${slots#*"$nl"}; fi
        # No redirects, automatic retries, curl config, or response bodies. On lost
        # replies the PUT might already have committed; do not try another slot.
        status=$(curl -qs --globoff --proto '=https' --connect-timeout 15 --max-time 1800 \
            -T "$file" -H 'Content-Type: application/octet-stream' -H 'If-None-Match: *' \
            -H "Content-Disposition: attachment; filename*=UTF-8''$name" -o /dev/null -w '%{http_code}' "$slot") \
            || fail "Upload not confirmed after $sent confirmed file(s). Ask the requester to check what arrived before retrying."
        case "$status" in
            2[0-9][0-9]) sent=$((sent + 1)); printf 'Sent %s of %s file(s).\n' "$sent" "$#"; break ;;
            412) continue ;;
            401|403) fail 'R2 rejected the upload. Check the request deadline or ask for a new link.' ;;
            413) fail 'R2 rejected the file as too large. Choose a smaller file.' ;;
            5[0-9][0-9]) fail "R2 returned HTTP $status after $sent confirmed file(s). Ask the requester to check what arrived before retrying." ;;
            *) fail "R2 returned HTTP $status. Stopped after $sent confirmed file(s)." ;;
        esac
    done
done
