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
