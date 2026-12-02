#!/usr/bin/env python3
"""Loopback-only original MP4 bytes, paced transfers and reversible fault gates.

Diagnostic fixture, never a player/proxy used by the ordinary demo. Groups and
traces are bounded; no production URLs or credentials are logged.
"""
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


def make_server(directory, port=0, chunk_delay=.08):
    files = {}
    for p in sorted(Path(directory).glob('*.mp4')):
        data = p.read_bytes()
        files['/' + p.name] = (data, '"' + hashlib.sha256(data).hexdigest() + '"')
    if not files:
        raise ValueError('No MP4 fixtures')
    lock = threading.Lock()
    groups = {}

    def group(name):
        if not re.fullmatch(r'[a-zA-Z0-9_-]{1,80}', name):
            raise ValueError('Invalid group')
        with lock:
            if name not in groups:
                if len(groups) >= 32:
                    raise ValueError('Group budget exceeded')
                groups[name] = dict(mode='good', active=0, started=0, completed=0,
                                    cancelled=0, bytes=0, heldHeaders=0,
                                    heldBody=0, maxActive=0, events=[])
            return groups[name]

    class Handler(BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'

        def log_message(self, *args):
            pass

        def reply(self, status, payload):
            data = json.dumps(payload).encode()
            self.send_response(status)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_HEAD(self):
            entry = files.get(urlsplit(self.path).path)
            if not entry:
                self.send_error(404)
                return
            data, etag = entry
            if self.headers.get('If-Match', etag) != etag:
                self.send_response(412)
                self.send_header('Content-Length', '0')
            else:
                self.send_response(200)
                self.send_header('Content-Type', 'video/mp4')
                self.send_header('Content-Length', str(len(data)))
                self.send_header('Accept-Ranges', 'bytes')
                self.send_header('ETag', etag)
            self.end_headers()

        def do_GET(self):
            uri = urlsplit(self.path)
            q = parse_qs(uri.query)
            try:
                state = group(q.get('group', ['default'])[0])
            except ValueError as e:
                self.reply(400, {'error': str(e)})
                return
            if uri.path == '/_control':
                mode = q.get('mode', ['good'])[0]
                if mode not in ('good', 'headers', 'body'):
                    self.reply(400, {'error': 'Invalid mode'})
                    return
                with lock:
                    state['mode'] = mode
                self.reply(200, {'mode': mode})
                return
            if uri.path == '/_stats':
                with lock:
                    snapshot = json.loads(json.dumps(state))
                self.reply(200, snapshot)
                return
            entry = files.get(uri.path)
            if not entry:
                self.reply(404, {})
                return
            data, etag = entry
            if self.headers.get('If-Match', etag) != etag:
                self.reply(412, {})
                return
            start, end = 0, len(data)
            value = self.headers.get('Range')
            if value:
                m = re.fullmatch(r'bytes=(\d+)-(\d*)', value)
                if not m:
                    self.reply(416, {})
                    return
                start = int(m[1])
                end = min(len(data), int(m[2]) + 1) if m[2] else len(data)
                if not 0 <= start < end <= len(data):
                    self.reply(416, {})
                    return
            born = time.monotonic()
            event = dict(start=start, end=end, sent=0)
            with lock:
                state['started'] += 1
                state['active'] += 1
                state['maxActive'] = max(state['active'], state['maxActive'])
                if len(state['events']) < 96:
                    state['events'].append(event)
            self.connection.settimeout(5)

            def peer_closed():
                return (select.select([self.connection], [], [], 0)[0]
                        and self.connection.recv(1, socket.MSG_PEEK) == b'')

            try:
                held = False
                while True:
                    with lock:
                        blocked = state['mode'] == 'headers'
                        if blocked and not held:
                            state['heldHeaders'] += 1
                            held = True
                    if not blocked:
                        break
                    if peer_closed():
                        raise ConnectionResetError('Peer cancelled headers')
                    time.sleep(.02)
                    if time.monotonic() - born > 40:
                        raise TimeoutError('Bounded fixture header hold')
                self.send_response(206 if value else 200)
                self.send_header('Content-Type', 'video/mp4')
                self.send_header('Content-Length', str(end-start))
                self.send_header('ETag', etag)
                self.send_header('Accept-Ranges', 'bytes')
                if value:
                    self.send_header('Content-Range', f'bytes {start}-{end-1}/{len(data)}')
                self.end_headers()
                event['headersMs'] = round((time.monotonic()-born)*1000)
                cursor = start
                held = False
                while cursor < end:
                    with lock:
                        blocked = state['mode'] == 'body'
                        if blocked and not held:
                            state['heldBody'] += 1
                            held = True
                    if peer_closed():
                        raise ConnectionResetError('Peer cancelled body')
                    # Preserve byte order; a single original byte every .5s
                    # keeps transport alive while starving useful video data.
                    count = 1 if blocked else min(32768, end-cursor)
                    self.wfile.write(data[cursor:cursor+count])
                    self.wfile.flush()
                    cursor += count
                    with lock:
                        state['bytes'] += count
                        event['sent'] += count
                    time.sleep(.5 if blocked else chunk_delay)
                    if time.monotonic()-born > 45:
                        raise TimeoutError('Bounded fixture body hold')
                with lock:
                    state['completed'] += 1
                    event['completedMs'] = round((time.monotonic()-born)*1000)
            except (OSError, TimeoutError):
                with lock:
                    state['cancelled'] += 1
                    event['cancelledMs'] = round((time.monotonic()-born)*1000)
                self.close_connection = True
            finally:
                with lock:
                    state['active'] -= 1

    server = ThreadingHTTPServer(('127.0.0.1', port), Handler)
    server.daemon_threads = True
    server.files, server.groups, server.state_lock = files, groups, lock
    return server


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--directory', type=Path, required=True)
    p.add_argument('--port', type=int, default=18847)
    p.add_argument('--manifest', type=Path, required=True)
    a = p.parse_args()
    server = make_server(a.directory, a.port)
    base = f'http://127.0.0.1:{server.server_port}'
    samples = [dict(id=name[1:], title='Housebell 原字节 '+name[1:],
                    url=base+name, etag=etag, contentLength=len(data))
               for name, (data, etag) in server.files.items()]
    a.manifest.write_text(json.dumps(dict(FAULT_BASE=base,
                                          FAULT_SAMPLES=json.dumps(samples))))
    print(f'Soak fixture ready: {len(samples)} files at {base}', flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == '__main__':
    main()
