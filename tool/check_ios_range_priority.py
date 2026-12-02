#!/usr/bin/env python3
"""Actual URLSession/store regression: two satisfied reads must not occupy both connections."""
import argparse
import hashlib
import json
import re
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path)
    parser.add_argument('--expect-blocked', action='store_true')
    args = parser.parse_args()
    prefix = bytes([0, 0, 0, 24]) + b'ftypisom' + bytes(4) + b'isommp42'
    data = prefix + bytes([37]) * (8 * 1024 * 1024 - len(prefix))
    etag = '"' + hashlib.sha256(data).hexdigest() + '"'

    probe_windows = []
    startup_windows, ordinary_windows, parked_windows = [], [], []
    bounded_startup_windows = []
    startup_ranges, bounded_startup_ranges = [], []
    tail_requests = {"/tail-overlap": [], "/tail-stalled": []}
    near_requests = {"/near-head": [], "/near-stalled": [], "/near-quick": []}
    stalled_rotate_ports = []
    stalled_rotate_followup_ports = []
    continuation_records = []
    continuation_started = threading.Event()
    preempt_started = threading.Event()

    class Handler(BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'

        def do_GET(self):
            if self.path in ('/wait-park-continuation', '/wait-preempt-continuation'):
                ready = (preempt_started if self.path == '/wait-preempt-continuation' else continuation_started).wait(5)
                self.send_response(200 if ready else 408)
                self.send_header('Content-Length', '0')
                self.end_headers()
                return
            match = re.fullmatch(r'bytes=(\d+)-(\d+)', self.headers.get('Range', ''))
            assert match and self.headers.get('If-Match') == etag
            start, end = map(int, match.groups())
            end += 1
            if self.path == '/probe':
                probe_windows.append(end - start)
            if self.path == '/startup-probe':
                startup_windows.append(end - start)
                startup_ranges.append([start, end - start])
            if self.path == '/ordinary-probe':
                ordinary_windows.append(end - start)
            if self.path == '/parked-probe':
                parked_windows.append(end - start)
            if self.path == '/bounded-startup-probe':
                bounded_startup_windows.append(end - start)
                bounded_startup_ranges.append([start, end - start])
            if self.path in tail_requests:
                tail_requests[self.path].append(start)
                if start in (0, len(data) - 4 * 65536):
                    time.sleep(.65)
            if self.path in near_requests:
                near_requests[self.path].append(start)
                if self.path != '/near-quick':
                    time.sleep(.65)
            record = None
            if self.path in ('/continuation', '/park-continuation', '/park-shared', '/cold-not-ready', '/preempt-continuation'):
                record = dict(case=self.path[1:], start=start, length=end - start,
                              requestedMs=time.monotonic() * 1000)
                continuation_records.append(record)
                if self.path == '/park-continuation' and start == 5 * 1024 * 1024:
                    continuation_started.set()
                if self.path == '/preempt-continuation' and start == 5 * 1024 * 1024:
                    preempt_started.set()
                    time.sleep(2)
                else:
                    time.sleep(.2)
            if self.path == '/overlap' and start > 0:
                time.sleep(2)
            if self.path == '/stalled-rotate':
                stalled_rotate_ports.append(self.client_address[1])
                if len(stalled_rotate_ports) == 1:
                    time.sleep(1.8)
            if self.path == '/stalled-rotate-followup':
                stalled_rotate_followup_ports.append(self.client_address[1])
            self.send_response(206)
            self.send_header('ETag', etag)
            self.send_header('Content-Type', 'text/html' if self.path == '/overlap' and start > 0 else 'video/mp4')
            self.send_header('Content-Length', str(end - start))
            if self.path == '/metrics-probe':
                self.send_header('Age', '123')
                self.send_header('X-Qnm-Cache', 'Hit')
                self.send_header('X-Reqid', 'metrics_request')
                self.send_header('X-M-Reqid', 'metrics_middle')
                self.send_header('Set-Cookie', 'must-not-be-exported')
            self.send_header('Content-Range', f'bytes {start}-{end - 1}/{len(data)}')
            self.end_headers()
            try:
                if self.path == '/near-peer':
                    time.sleep(1.5)
                    self.wfile.write(data[start:end])
                elif self.path in near_requests and start == 0:
                    split = start + 65536
                    self.wfile.write(data[start:split])
                    self.wfile.flush()
                    time.sleep(.25 if self.path == '/near-head' else 2)
                    self.wfile.write(data[split:end])
                elif self.path in tail_requests and start in (0, len(data) - 4 * 65536):
                    split = start + 65536
                    self.wfile.write(data[start:split])
                    self.wfile.flush()
                    time.sleep(2 if start == 0 or self.path == '/tail-stalled' else .25)
                    self.wfile.write(data[split:end])
                elif record is not None:
                    chunk = 4096 if self.path == '/park-shared' else 64 * 1024
                    for cursor in range(start, end, chunk):
                        self.wfile.write(data[cursor:min(end, cursor + chunk)])
                        self.wfile.flush()
                        time.sleep(.002 if self.path == '/park-shared' else .025)
                    record['completedMs'] = time.monotonic() * 1000
                elif self.path == '/overlap' and start == 0:
                    split = start + 64 * 1024
                    self.wfile.write(data[start:split])
                    self.wfile.flush()
                    time.sleep(.4)
                    self.wfile.write(data[split:end])
                elif self.path.startswith('/slow-'):
                    split = min(end, start + 128 * 1024)
                    self.wfile.write(data[start:split])
                    self.wfile.flush()
                    # Keep the connection alive while its satisfied consumer is gone.
                    for _ in range(8):
                        time.sleep(.5)
                        self.wfile.write(data[split:split + 1])
                        self.wfile.flush()
                        split += 1
                    self.wfile.write(data[split:end])
                else:
                    self.wfile.write(data[start:end])
            except (BrokenPipeError, ConnectionResetError):
                if record is not None:
                    record['cancelledMs'] = time.monotonic() * 1000
                pass

        def log_message(self, *_):
            pass

    class Server(ThreadingHTTPServer):
        def handle_error(self, request, client_address):
            if isinstance(sys.exc_info()[1], (BrokenPipeError, ConnectionResetError)):
                return
            super().handle_error(request, client_address)

    root = Path(__file__).resolve().parents[1]
    source = root / 'packages/brighton_native_avfoundation/darwin/brighton_native_avfoundation/Sources/brighton_native_avfoundation'
    server = Server(('127.0.0.1', 0), Handler)
    server.daemon_threads = True
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        with tempfile.TemporaryDirectory(prefix='brighton-range-priority-') as directory:
            binary = Path(directory) / 'check'
            subprocess.run(['swiftc', *(str(source / name) for name in
                ['BrightonRangePolicy.swift', 'BrightonRangeDiskCache.swift', 'BrightonRangeStore.swift']),
                str(root / 'tool/check_ios_range_priority.swift'), '-o', str(binary)], check=True)
            result = subprocess.run([str(binary), f'http://127.0.0.1:{server.server_port}', etag,
                str(len(data)), str(Path(directory) / 'cache')], capture_output=True, text=True, timeout=30)
            if result.returncode:
                sys.stderr.write(result.stderr)
                result.check_returncode()
            report = json.loads(result.stdout.split('BRIGHTON_RANGE_PRIORITY_JSON=')[-1])
            report['probeRequestBytes'] = probe_windows
            report['boundedProbe'] = 1 <= len(probe_windows) <= 3 and all(n == 262144 for n in probe_windows)
            report['passed'] = report['passed'] and report['boundedProbe']
            report['startupRequestBytes'] = startup_windows
            report['ordinaryRequestBytes'] = ordinary_windows
            report['parkedRequestBytes'] = parked_windows
            mib = 1024 * 1024
            # These leases never acknowledge a decoded target: no continuation.
            required = [[mib, 4 * mib], [6 * mib, mib]]
            report['startupRequestRanges'] = startup_ranges
            report['oneShotSelectedStartup'] = startup_ranges == required and ordinary_windows == parked_windows == [mib]
            report['boundedStartupRequestBytes'] = bounded_startup_windows
            bounded_required = [[mib, mib], [3 * mib, 4 * mib]]
            report['boundedStartupRequestRanges'] = bounded_startup_ranges
            report['oneShotSelectedStartup'] = report['oneShotSelectedStartup'] and bounded_startup_ranges == bounded_required
            complete = [x for x in continuation_records if x['case'] == 'continuation']
            report['continuationRecords'] = continuation_records
            report['oneOptionalContinuationOverlaps'] = (
                len(complete) == 2
                and [[x['start'], x['length']] for x in complete] == [[mib, 4 * mib], [5 * mib, mib]]
                and all('completedMs' in x for x in complete)
                and complete[1]['requestedMs'] < complete[0]['completedMs'])
            shared = [x for x in continuation_records if x['case'] == 'park-shared']
            report['parkedOwnerDoesNotContinueSharedRead'] = (
                len(shared) == 1 and shared[0]['start'] == mib
                and shared[0]['length'] == 4 * mib and 'completedMs' in shared[0])
            report['passed'] = report['passed'] and report['parkedOwnerDoesNotContinueSharedRead']
            cold = [x for x in continuation_records if x['case'] == 'cold-not-ready']
            report['firstFramePriorityGuard'] = (
                len(cold) == 1 and cold[0]['start'] == mib
                and cold[0]['length'] == 4 * mib and 'completedMs' in cold[0])
            report['passed'] = report['passed'] and report['firstFramePriorityGuard']
            preempt = [x for x in continuation_records if x['case'] == 'preempt-continuation']
            report['urgentReadPreemptsContinuationFirst'] = (
                len(preempt) == 2 and preempt[0]['start'] == mib
                and 'completedMs' in preempt[0] and preempt[1]['start'] == 5 * mib
                and 'cancelledMs' in preempt[1] and report['continuationUrgentReadMs'] < 1500)
            report['passed'] = report['passed'] and report['urgentReadPreemptsContinuationFirst']
            report['passed'] = report['passed'] and report['oneOptionalContinuationOverlaps']
            report['passed'] = report['passed'] and report['oneShotSelectedStartup']
            prefix_and_tail = [0, len(data) - 4 * 65536]
            report['tailRequests'] = tail_requests
            report['tailOverlapPreservesHead'] = sorted(tail_requests['/tail-overlap']) == prefix_and_tail
            report['stalledTailYieldsToDirectRead'] = (
                sorted(tail_requests['/tail-stalled']) == prefix_and_tail + [len(data) - 65536]
                and report['stalledTailMs'] < 1400)
            report['passed'] &= report['tailOverlapPreservesHead'] and report['stalledTailYieldsToDirectRead']
            report['nearRequests'] = near_requests
            report['nearHeadPublishesBeforeDuplicate'] = near_requests['/near-head'] == [0]
            report['nearStallFallsBack'] = sorted(near_requests['/near-stalled']) == [0, 3 * 65536] and report['nearStalledMs'] < 1400
            report['nearQuickDoesNotWaitForStalledBody'] = sorted(near_requests['/near-quick']) == [0, 3 * 65536] and report['nearQuickMs'] < 300
            report['passed'] &= report['nearHeadPublishesBeforeDuplicate'] and report['nearStallFallsBack'] and report['nearQuickDoesNotWaitForStalledBody']
            report['stalledRotatePorts'] = stalled_rotate_ports
            report['stalledRotateFollowupPorts'] = stalled_rotate_followup_ports
            report['passed'] &= (
                report.get('normalSessionRotations') == 0
                and report.get('timeoutSessionRotations') == 1
                and report.get('stalledRotateSucceeded') is True
                and report.get('stalledFollowupReused') is True
                and len(stalled_rotate_ports) == 2
                and stalled_rotate_ports[0] != stalled_rotate_ports[1]
                and stalled_rotate_followup_ports == [stalled_rotate_ports[1]]
            )
            if args.output:
                args.output.write_text(json.dumps(report, indent=2) + '\n')
            print(json.dumps(report, separators=(',', ':')))
            assert report['passed'] is not args.expect_blocked
    finally:
        server.shutdown()
        server.server_close()


if __name__ == '__main__':
    main()
