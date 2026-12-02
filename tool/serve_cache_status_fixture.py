#!/usr/bin/env python3
"""Single-player cache diagnostics: original bytes, delayed HEAD, offline gate."""
import argparse
import json
import select
import socket
import threading
import time
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

from serve_feed_soak_fixture import make_server


def make_cache_server(directory, port=0, head_delay=4):
    server = make_server(directory, port, chunk_delay=.005)
    original = server.RequestHandlerClass
    lock = threading.Lock()
    state = dict(mode='good', heads=0, gets=0, activeHeads=0,
                 cancelledHeads=0, completedHeads=0)

    class Handler(original):
        def do_HEAD(self):
            cancelled = False
            with lock:
                state['heads'] += 1
                state['activeHeads'] += 1
                mode = state['mode']
            try:
                if mode == 'headslow':
                    deadline = time.monotonic() + head_delay
                    while time.monotonic() < deadline:
                        readable, _, _ = select.select([self.connection], [], [], .02)
                        if readable:
                            try:
                                disconnected = not self.connection.recv(1, socket.MSG_PEEK)
                            except OSError:
                                disconnected = True
                            if disconnected:
                                cancelled = True
                                self.close_connection = True
                                return
                            time.sleep(.02)
                if mode == 'offline':
                    self.send_response(503)
                    self.send_header('Content-Length', '0')
                    self.end_headers()
                else:
                    super().do_HEAD()
            except (BrokenPipeError, ConnectionResetError):
                cancelled = True
            finally:
                with lock:
                    state['activeHeads'] -= 1
                    state['cancelledHeads' if cancelled else 'completedHeads'] += 1

        def do_GET(self):
            u = urlsplit(self.path)
            if u.path == '/_cache_control':
                mode = parse_qs(u.query).get('mode', ['good'])[0]
                if mode not in ('good', 'headslow', 'offline'):
                    self.reply(400, {})
                    return
                with lock:
                    state['mode'] = mode
                self.reply(200, {'mode': mode})
                return
            if u.path == '/_cache_stats':
                with lock:
                    snapshot = dict(state)
                self.reply(200, snapshot)
                return
            if u.path.endswith('.mp4'):
                with lock:
                    state['gets'] += 1
                    offline = state['mode'] == 'offline'
                if offline:
                    self.reply(503, {})
                    return
            super().do_GET()

    server.RequestHandlerClass = Handler
    server.cache_state, server.cache_lock = state, lock
    return server


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--directory', type=Path, required=True)
    p.add_argument('--port', type=int, default=18851)
    a = p.parse_args()
    server = make_cache_server(a.directory, a.port)
    print(f'Cache fixture ready: http://127.0.0.1:{server.server_port}', flush=True)
    try:
        server.serve_forever()
    finally:
        server.server_close()


if __name__ == '__main__':
    main()
