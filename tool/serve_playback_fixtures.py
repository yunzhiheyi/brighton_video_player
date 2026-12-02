#!/usr/bin/env python3
"""Serve local MP4 fixtures with exact Range/HEAD and strong content validators."""
import argparse
import hashlib
import json
import re
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit, parse_qs


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--directory', type=Path, required=True)
    parser.add_argument('--port', type=int, default=18765)
    parser.add_argument('--manifest', type=Path, required=True)
    parser.add_argument('--native-cache-checks', action='store_true',
                        help='Enable loopback-only counters and response faults for native cache tests')
    args = parser.parse_args()
    files = {}
    samples = []
    for path in sorted(args.directory.glob('*.mp4')):
        data = path.read_bytes()
        etag = '"' + hashlib.sha256(data).hexdigest() + '"'
        name = path.name
        files['/' + name] = (data, etag)
        samples.append(dict(id=name, title='Local fixture: ' + name,
                            url=f'http://127.0.0.1:{args.port}/{name}', etag=etag,
                            contentLength=len(data)))
    if not samples:
        parser.error('No MP4 files found')

    counts = {}
    counts_lock = threading.Lock()
    body_tick_lock = threading.Lock()
    next_body_tick = 0.0

    def shared_body_tick():
        nonlocal next_body_tick
        with body_tick_lock:
            now = time.monotonic()
            turn = max(now, next_body_tick)
            next_body_tick = turn + .08
        time.sleep(max(0, turn - time.monotonic()))

    class Handler(BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'

        def do_HEAD(self):
            self.serve(False)

        def do_GET(self):
            self.serve(True)

        def serve(self, body):
            uri = urlsplit(self.path)
            query = parse_qs(uri.query)
            if args.native_cache_checks and uri.path == '/_stats':
                with counts_lock:
                    data = json.dumps(counts).encode()
                self.send_response(200)
                self.send_header('Content-Length', str(len(data)))
                self.end_headers()
                if body:
                    self.wfile.write(data)
                return
            entry = files.get(uri.path)
            if entry is None:
                self.send_error(404)
                return
            data, etag = entry
            mode = query.get('mode', [''])[0] if args.native_cache_checks else ''
            if mode == 'wrong_prefix':
                data = b'<html>not an MP4</html>'.ljust(24, b' ') + data[24:]
            occurrence = 0
            def trace(phase, **fields):
                if args.native_cache_checks and query.get('trace') == ['1']:
                    tag = query.get('tag', ['untagged'])[0]
                    match = re.fullmatch(r'bytes=(\d+)-(\d+)', self.headers.get('Range', ''))
                    if match and re.fullmatch(r'[a-z0-9_-]{1,64}', tag):
                        print('BRIGHTON_FIXTURE_RANGE=' + json.dumps(dict(
                            phase=phase, tag=tag, start=int(match[1]), end=int(match[2]),
                            monotonicMs=round(time.monotonic() * 1000, 3), **fields)), flush=True)
            trace('request')
            if args.native_cache_checks:
                # Track only bounded test tags, never paths, signatures or headers.
                tag = query.get('tag', ['untagged'])[0]
                if re.fullmatch(r'[a-z0-9_-]{1,64}', tag):
                    with counts_lock:
                        if tag in counts or len(counts) < 128:
                            counts[tag] = counts.get(tag, 0) + 1
                            occurrence = counts[tag]
            if self.headers.get('If-Match', etag) != etag:
                self.send_response(412)
                self.send_header('Content-Length', '0')
                self.end_headers()
                return
            if mode in ('status_once', 'status_three', 'status_always') and (occurrence <= (3 if mode == 'status_three' else 1) or mode == 'status_always'):
                self.send_response(503)
                self.send_header('Content-Length', '0')
                self.end_headers()
                return
            if mode in ('slow_headers', 'water_slow_headers'):
                time.sleep(8 if mode == 'water_slow_headers' else 3)
            if mode == 'window_headers':
                time.sleep(.5)
            if mode in ('frame_headers', 'frame_paced', 'frame_link_paced'):
                time.sleep(1.2)
            if mode == 'frame_timeout':
                match = re.fullmatch(r'bytes=(\d+)-(\d+)', self.headers.get('Range', ''))
                if match and 4 * 1024 * 1024 <= int(match[1]) < len(data) - 256 * 1024:
                    time.sleep(12)
            if mode == 'cold_headers':
                time.sleep(6)
            size = len(data)
            start, end = 0, size
            partial = False
            value = self.headers.get('Range')
            if value and self.headers.get('If-Range', etag) == etag:
                match = re.fullmatch(r'bytes=(\d*)-(\d*)', value)
                valid = bool(match and any(match.groups()))
                if valid:
                    a, b = match.groups()
                    if a:
                        start = int(a)
                        end = min(size, int(b) + 1) if b else size
                    else:
                        start = max(0, size - int(b))
                    valid = start < end and start < size
                if not valid:
                    self.send_response(416)
                    self.send_header('Content-Range', f'bytes */{size}')
                    self.send_header('Content-Length', '0')
                    self.end_headers()
                    return
                partial = True
            if mode == 'metadata_delay' and start > size // 2:
                time.sleep(1.2)
            trace('headers')
            self.send_response(206 if partial else 200)
            self.send_header('Content-Type', 'text/plain; charset=utf-8'
                             if mode == 'range_text' and start > 0 else 'video/mp4')
            self.send_header('Content-Length', str(end - start))
            self.send_header('Accept-Ranges', 'bytes')
            self.send_header('ETag', '"wrong-version"' if mode == 'wrong_etag' else etag)
            if partial:
                reported_start = start + 1 if mode == 'wrong_range' else start
                self.send_header('Content-Range', f'bytes {reported_start}-{end - 1}/{size}')
            self.end_headers()
            if body:
                try:
                    if mode in ('truncate_once', 'truncate_always') and (occurrence == 1 or mode == 'truncate_always'):
                        self.wfile.write(data[start:min(start + 4096, end)])
                        self.wfile.flush()
                        self.close_connection = True
                    elif mode in ('burst_stall', 'startup_stall', 'water_stall'):
                        split = min(end, start + (64 if mode == 'startup_stall' else 576 if mode == 'water_stall' else 256) * 1024)
                        self.wfile.write(data[start:split])
                        self.wfile.flush()
                        # Starve media frames without exceeding URLSession's
                        # five-second idle timeout. These are original bytes.
                        cursor = split
                        for _ in range(6):
                            time.sleep(1)
                            if cursor < end:
                                self.wfile.write(data[cursor:cursor + 1])
                                self.wfile.flush()
                                cursor += 1
                        self.wfile.write(data[cursor:end])
                    elif mode == 'paced':
                        for offset in range(start, end, 65536):
                            self.wfile.write(data[offset:min(offset + 65536, end)])
                            self.wfile.flush()
                            time.sleep(.2)
                    elif mode in ('frame_paced', 'frame_link_paced'):
                        for offset in range(start, end, 65536):
                            if mode == 'frame_link_paced':
                                shared_body_tick()
                            self.wfile.write(data[offset:min(offset + 65536, end)])
                            self.wfile.flush()
                            if mode == 'frame_link_paced':
                                trace('body_chunk', offset=offset, bytes=min(65536, end - offset))
                            else:
                                time.sleep(.08)
                    elif mode == 'slow':
                        for offset in range(start, end, 4096):
                            self.wfile.write(data[offset:min(offset + 4096, end)])
                            self.wfile.flush()
                            time.sleep(0.1)
                    elif query.get('trace_chunks') == ['1']:
                        # Opt-in experiment accounting; bytes successfully handed
                        # to the socket, not a CDN bill or client consumption.
                        for offset in range(start, end, 65536):
                            chunk = data[offset:min(offset + 65536, end)]
                            self.wfile.write(chunk)
                            self.wfile.flush()
                            trace('body_chunk', offset=offset, bytes=len(chunk))
                    else:
                        self.wfile.write(data[start:end])
                except (BrokenPipeError, ConnectionResetError):
                    trace('cancelled')
                    pass
                else:
                    trace('body_done')

        def log_message(self, format, *args):
            pass

    server = ThreadingHTTPServer(('127.0.0.1', args.port), Handler)
    args.manifest.write_text(json.dumps(dict(VIDEO_SAMPLES=json.dumps(samples),
                                            PLAYBACK_STRATEGY='direct'), indent=2))
    print(f'Local fixtures ready: {len(samples)}, loopback port {args.port}', flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == '__main__':
    main()
