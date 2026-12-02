#!/usr/bin/env python3
"""Loopback MP4 fixture for selected-video timeout, retry and cancellation tests."""
import argparse
import hashlib
import json
import re
import select
import socket
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--video', type=Path, required=True)
    parser.add_argument('--port', type=int, default=18842)
    parser.add_argument('--manifest', type=Path, required=True)
    parser.add_argument('--report', type=Path, required=True)
    args = parser.parse_args()
    data = args.video.read_bytes()
    etag = '"' + hashlib.sha256(data).hexdigest() + '"'
    lock = threading.Lock()
    started, released, events = {}, set(), []

    class Handler(BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'

        def log_message(self, *args):
            pass

        def do_GET(self):
            uri = urlsplit(self.path)
            query = parse_qs(uri.query)
            tag = query.get('tag', [''])[0]
            if uri.path == '/_stats':
                with lock:
                    body = json.dumps(events).encode()
                self.send_response(200)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if not re.fullmatch(r'[a-zA-Z0-9_-]{1,96}', tag):
                self.send_error(400)
                return
            if uri.path == '/_release':
                with lock:
                    if tag in started:
                        released.add(tag)
                self.send_response(200)
                self.send_header('Content-Length', '0')
                self.end_headers()
                return
            if uri.path != '/video.mp4':
                self.send_error(404)
                return
            match = re.fullmatch(r'bytes=(\d+)-(\d+)', self.headers.get('Range', ''))
            if not match or self.headers.get('If-Match') != etag:
                self.send_error(412)
                return
            start, end = map(int, match.groups())
            end += 1
            if not 0 <= start < end <= len(data):
                self.send_error(416)
                return
            mode = query.get('mode', ['good'])[0]
            if mode not in ('good', 'never', 'recover9', 'recover13'):
                self.send_error(400)
                return
            with lock:
                if len(events) >= 512:
                    self.send_error(503)
                    return
                t0 = started.setdefault(tag, time.monotonic())
                event = dict(tag=tag, mode=mode, start=start, end=end,
                             receivedMs=(time.monotonic() - t0) * 1000)
                events.append(event)

            def trace(phase):
                with lock:
                    event[phase] = (time.monotonic() - t0) * 1000

            delay = dict(recover9=9, recover13=13, never=40).get(mode, 0)
            while time.monotonic() - t0 < delay:
                with lock:
                    free = tag in released
                if free:
                    break
                time.sleep(.02)
                try:
                    if (select.select([self.connection], [], [], 0)[0]
                            and self.connection.recv(1, socket.MSG_PEEK) == b''):
                        trace('cancelledMs')
                        return
                except OSError:
                    trace('cancelledMs')
                    return
            try:
                trace('headersMs')
                self.send_response(206)
                self.send_header('Content-Type', 'video/mp4')
                self.send_header('Content-Range', f'bytes {start}-{end-1}/{len(data)}')
                self.send_header('Content-Length', str(end - start))
                self.send_header('ETag', etag)
                self.end_headers()
                self.wfile.write(data[start:end])
                self.wfile.flush()
                trace('completedMs')
            except (BrokenPipeError, ConnectionResetError):
                trace('cancelledMs')

    server = ThreadingHTTPServer(('127.0.0.1', args.port), Handler)
    args.manifest.write_text(json.dumps(dict(FAULT_BASE=f'http://127.0.0.1:{args.port}',
                                              FAULT_ETAG=etag, FAULT_LENGTH=len(data)), indent=2))
    print(f'Recovery fixture ready: loopback port {args.port}', flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        with lock:
            args.report.write_text(json.dumps(events, indent=2))


if __name__ == '__main__':
    main()
