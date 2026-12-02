#!/usr/bin/env python3
"""Read public page media references; publish only Range-verified MP4 samples.

No login, guessed file names, full downloads, or private API calls are used.
The CDN vendor is recorded as unknown unless independently established.
"""
import argparse
import hashlib
import html
from html.parser import HTMLParser
from http.client import HTTPException
import json
from pathlib import Path
import re
import struct
import sys
import time
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import Request, urlopen, build_opener, HTTPRedirectHandler

PAGE = 'https://www.housebell.com/property/video'
LIMIT = 65536
VIDEO_FIELD = re.compile(r'video|play|media|source|contenturl', re.I)
IMAGE_FIELD = re.compile(r'cover|poster|thumb|image|picture|avatar', re.I)


def media_url(value, typed=False):
    if not isinstance(value, str):
        return None
    value = html.unescape(value).replace('\\/', '/')
    try:
        parsed = urlsplit(value)
    except ValueError:
        return None
    if parsed.scheme not in ('http', 'https') or not parsed.hostname or parsed.username:
        return None
    if parsed.path.startswith('/property/'):
        return None
    if re.search(r'\.(jpg|jpeg|png|webp|gif|svg)(?:$|[~?])', parsed.path, re.I):
        return None
    if re.search(r'vframe|imageview|imageprocess|watermark', parsed.query, re.I):
        return None
    if typed or re.search(r'\.(mp4|m4v)(?:$|~)', parsed.path, re.I):
        return value
    return None


class PageData(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.references = []
        self.scripts = []
        self.script = None

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag in ('video', 'source') and attrs.get('src'):
            self.references.append(attrs['src'])
        if tag == 'script':
            self.script = [attrs, '']

    def handle_data(self, data):
        if self.script is not None:
            self.script[1] += data

    def handle_endtag(self, tag):
        if tag == 'script' and self.script is not None:
            self.scripts.append(self.script)
            self.script = None


def unflatten_nuxt(table):
    """Decode JSON devalue references without evaluating page JavaScript."""
    memo = {}

    def decode(index, depth=0):
        if depth > 80:
            return None
        if not isinstance(index, int) or isinstance(index, bool):
            return index
        if index < 0 or index >= len(table):
            return None
        if index in memo:
            return memo[index]
        node = table[index]
        if isinstance(node, dict):
            result = {}
            memo[index] = result
            for key, value in node.items():
                result[key] = decode(value, depth + 1)
            return result
        if isinstance(node, list):
            if node and node[0] in ('Reactive', 'ShallowReactive', 'Ref', 'ShallowRef'):
                memo[index] = None
                result = decode(node[1], depth + 1) if len(node) > 1 else None
                memo[index] = result
                return result
            result = []
            memo[index] = result
            result.extend(decode(value, depth + 1) for value in node)
            return result
        memo[index] = node
        return node

    return [decode(i) for i in range(len(table))]


def extract_samples(page):
    parser = PageData()
    parser.feed(page)
    samples = {}

    def add(value, title=None, typed=False, poster=None):
        url = media_url(value, typed)
        if url is None:
            return
        identity = hashlib.sha256(url.encode()).hexdigest()[:16]
        row = samples.setdefault(url, {'id': identity, 'url': url,
            'title': f'Housebell video {len(samples) + 1}', 'sourcePage': PAGE,
            'cdnVendor': 'unknown', 'verified': False})
        if isinstance(title, str) and title.strip():
            row['title'] = title.strip()
        if isinstance(poster, str):
            try:
                parsed = urlsplit(poster)
                if parsed.scheme in ('http', 'https') and parsed.hostname and not parsed.username:
                    row['posterUrl'] = poster
            except ValueError:
                pass

    visited = set()

    def walk(node, typed=False, title=None, depth=0):
        if depth > 100:
            return
        if isinstance(node, (dict, list)):
            if id(node) in visited:
                return
            visited.add(id(node))
        if isinstance(node, dict):
            title = next((node[key] for key in ('videoTitle', 'title', 'name', 'projectName',
                'propertyName', 'enName') if isinstance(node.get(key), str)), title)
            poster = next((node[key] for key in ('videoCoverUrl', 'posterUrl', 'thumbnailUrl')
                if isinstance(node.get(key), str) and node[key]), None)
            typed = typed or str(node.get('@type', '')).lower() == 'videoobject'
            for key, value in node.items():
                if IMAGE_FIELD.search(key):
                    continue
                video = typed or bool(VIDEO_FIELD.search(key))
                if isinstance(value, str):
                    add(value, title, video, poster)
                else:
                    # A video list also contains agents, contact links and
                    # property objects. Its name does not make every nested
                    # extensionless URL a media source.
                    walk(value, typed or key.lower() in ('video', 'source', 'media'),
                        title, depth + 1)
        elif isinstance(node, list):
            for value in node:
                walk(value, typed, title, depth + 1)
        elif isinstance(node, str):
            add(node, title, typed)

    for reference in parser.references:
        add(reference, typed=True)
    for attrs, text in parser.scripts:
        if attrs.get('type') not in ('application/json', 'application/ld+json'):
            continue
        try:
            data = json.loads(text)
            if attrs.get('id') == '__NUXT_DATA__' and isinstance(data, list):
                data = unflatten_nuxt(data)
            # Objects from a previous JSON script can have been collected.
            # Their Python ids must not suppress unrelated Nuxt objects.
            visited.clear()
            walk(data)
        except (ValueError, TypeError, RecursionError):
            continue
    # Also handles escaped MP4 strings in inline configuration, without eval.
    normalized = html.unescape(page).replace('\\u002F', '/').replace('\\/', '/')
    for value in re.findall(r'https?://[^\s\x00-\x20"<>\\]+', normalized):
        add(value)
    return list(samples.values())


def has_mp4_brand(prefix):
    if len(prefix) < 16 or prefix[4:8] != b'ftyp':
        return False
    size = struct.unpack('>I', prefix[:4])[0]
    if size < 16 or size > len(prefix):
        return False
    brands = [prefix[8:12]] + [prefix[i:i + 4] for i in range(16, size, 4)]
    return bool(set(brands) & {b'isom', b'iso2', b'iso3', b'iso4', b'iso5',
        b'iso6', b'mp41', b'mp42', b'avc1', b'M4V ', b'MSNV'})


def allowed_media_url(url, hosts):
    try:
        parsed = urlsplit(url)
        return (parsed.scheme in ('http', 'https') and not parsed.username
            and not parsed.password and parsed.hostname is not None
            and parsed.hostname.lower().rstrip('.') in hosts)
    except ValueError:
        return False


class MediaRedirects(HTTPRedirectHandler):
    def __init__(self, hosts):
        self.hosts = hosts

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if not allowed_media_url(newurl, self.hosts):
            raise URLError('media_host_not_allowed')
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def _open_media(request, timeout, hosts):
    return build_opener(MediaRedirects(hosts)).open(request, timeout=timeout)


def probe(row, timeout=15, allowed_hosts=None):
    if allowed_hosts is None:
        # Direct callers authorize this URL's host, never arbitrary redirects.
        try:
            allowed_hosts = {(urlsplit(row['url']).hostname or '').lower().rstrip('.')}
        except ValueError:
            allowed_hosts = set()
    if not allowed_media_url(row['url'], allowed_hosts):
        row.update({'verified': False, 'probeError': 'media_host_not_allowed'})
        return row
    request = Request(row['url'], headers={'Range': f'bytes=0-{LIMIT - 1}',
        'Accept-Encoding': 'identity', 'User-Agent': 'BrightonMediaCheck/1.0'})
    start = time.monotonic()
    try:
        with _open_media(request, timeout, allowed_hosts) as response:
            headers = {key.lower(): value for key, value in response.headers.items()}
            first = response.read(1)
            first_ms = round((time.monotonic() - start) * 1000, 2)
            prefix = first + response.read(LIMIT - len(first))
            match = re.fullmatch(r'bytes 0-(\d+)/(\d+)', headers.get('content-range', ''))
            total = int(match[2]) if match else None
            range_ok = response.status == 206 and match is not None and total > 0
            if range_ok:
                range_ok = (int(match[1]) + 1 == min(LIMIT, total)
                    and len(prefix) == min(LIMIT, total)
                    and headers.get('content-encoding', 'identity').lower() == 'identity')
            row.update({'httpStatus': response.status, 'rangeSupported': bool(range_ok),
                'contentType': headers.get('content-type'), 'totalBytes': total,
                'etag': headers.get('etag'), 'firstProbeByteMs': first_ms,
                'probeBytes': len(prefix), 'mp4BrandConfirmed': has_mp4_brand(prefix),
                'observedCdnHeaders': {key: value for key, value in headers.items()
                    if key.startswith(('x-qiniu', 'x-reqid', 'x-cache', 'via', 'server'))}})
            row['verified'] = bool(range_ok and row['mp4BrandConfirmed'])
            if row['verified']:
                row['contentLength'] = total
    except (HTTPError, URLError, HTTPException, OSError, ValueError):
        # Do not print exceptions containing signed URLs or credentials.
        row.update({'verified': False, 'probeError': 'request_failed'})
    return row


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('--html', type=Path, help='Read a saved public page HTML')
    cli.add_argument('--allow-media-host', action='append', default=[],
        help='Exact media/redirect hostname allowed for verification; repeat for each CDN')
    cli.add_argument('--verify', action='store_true', help='Probe up to 64 KiB per candidate')
    cli.add_argument('--count', type=int, default=15)
    cli.add_argument('--minimum', type=int, default=12)
    cli.add_argument('--output', type=Path, default=Path('housebell-samples.local.json'))
    args = cli.parse_args()
    if not 1 <= args.minimum <= args.count <= 40:
        cli.error('Require 1 <= minimum <= count <= 40')
    report = args.output.with_suffix('.report.json')
    try:
        if args.html:
            page = args.html.read_text(encoding='utf-8')
        else:
            request = Request(PAGE, headers={'User-Agent': 'BrightonMediaCheck/1.0'})
            with urlopen(request, timeout=20) as response:
                page = response.read(8 * 1024 * 1024).decode('utf-8')
    except (OSError, URLError, HTTPException, ValueError) as error:
        failure = {'kind': 'page_read_failed', 'errorType': type(error).__name__}
        if isinstance(error, HTTPError):
            failure['httpStatus'] = error.code
            if (error.headers or {}).get('cf-mitigated', '').lower() == 'challenge':
                failure['kind'] = 'cloudflare_challenge'
            error.close()
        # Record the failed attempt without replacing a working sample file or
        # serializing exception text, cookies, request headers, or signed URLs.
        report.parent.mkdir(parents=True, exist_ok=True)
        report.write_text(json.dumps({'sourcePage': PAGE,
            'collectionStatus': 'page_read_failed', 'failure': failure,
            'candidates': [], 'verifiedCount': 0},
            ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
        reason = ('Housebell requires Cloudflare verification.'
            if failure['kind'] == 'cloudflare_challenge'
            else 'Cannot read Housebell HTML.')
        print(f'{reason} Use --html with a saved public page. '
            f'Existing samples preserved. Report: {report}', file=sys.stderr)
        return 2
    rows = extract_samples(page)
    selected = []
    if args.verify:
        allowed_hosts = {value.lower().rstrip('.') for value in args.allow_media_host}
        if not allowed_hosts or any(not re.fullmatch(r'[a-z0-9.-]+', host) for host in allowed_hosts):
            print('Verification requires --allow-media-host for each trusted CDN hostname; '
                'existing samples preserved.', file=sys.stderr)
            return 2
        for row in rows[:40]:
            probe(row, allowed_hosts=allowed_hosts)
            if row['verified']:
                selected.append(row)
            if len(selected) >= args.count:
                break
    report.parent.mkdir(parents=True, exist_ok=True)
    report.write_text(json.dumps({'sourcePage': PAGE,
        'collectionStatus': 'page_read', 'candidates': rows,
        'verifiedCount': len(selected),
        'timingEvidence': 'HTTP probe first byte; not native playback or visible frame'},
        ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    if len(selected) < args.minimum:
        print(f'Found {len(rows)} candidate URLs, verified {len(selected)} MP4/206; '
            f'need {args.minimum}. Report: {report}', file=sys.stderr)
        return 1
    # The compile-time value is a JSON string consumed by String.fromEnvironment.
    args.output.write_text(json.dumps({'VIDEO_SAMPLES': json.dumps(selected,
        ensure_ascii=False), 'PLAYBACK_STRATEGY': 'direct'},
        ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    print(f'Published {len(selected)} verified samples: {args.output}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
