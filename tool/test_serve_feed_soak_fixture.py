"""Real HTTP checks for the diagnostic fixture, including reversible holds."""
import hashlib
import http.client
import json
import tempfile
import threading
import time
import unittest
from pathlib import Path

from serve_feed_soak_fixture import make_server


class SoakFixtureTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.data = bytes(range(256)) * 1024
        Path(self.tmp.name, 'original.mp4').write_bytes(self.data)
        self.server = make_server(self.tmp.name, chunk_delay=.001)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(2)
        self.tmp.cleanup()

    def get(self, path, headers=None):
        c = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=3)
        c.request('GET', path, headers=headers or {})
        r = c.getresponse()
        status, h, data = r.status, dict(r.getheaders()), r.read()
        c.close()
        return status, h, data

    def control(self, mode):
        self.assertEqual(self.get('/_control?group=test&mode='+mode)[0], 200)

    def stats(self):
        return json.loads(self.get('/_stats?group=test')[2])

    def until(self, done):
        end = time.monotonic()+3
        while not done() and time.monotonic() < end:
            time.sleep(.01)
        self.assertTrue(done())

    def test_range_identity_and_invalid_validator(self):
        status, h, body = self.get('/original.mp4?group=test', {'Range': 'bytes=19-65570'})
        self.assertEqual(status, 206)
        self.assertEqual(body, self.data[19:65571])
        self.assertEqual(h['Content-Range'], f'bytes 19-65570/{len(self.data)}')
        self.assertEqual(h['ETag'], '"'+hashlib.sha256(self.data).hexdigest()+'"')
        self.assertEqual(self.get('/original.mp4', {'If-Match': '"wrong"'})[0], 412)
        self.assertEqual(self.get('/original.mp4', {'Range': 'bytes=999999-'})[0], 416)

    def test_head_has_object_length_without_video_body(self):
        c = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=3)
        c.request('HEAD', '/original.mp4')
        r = c.getresponse()
        self.assertEqual(r.status, 200)
        self.assertEqual(int(r.getheader('Content-Length')), len(self.data))
        self.assertEqual(r.read(), b'')
        c.close()

    def test_header_hold_releases_complete_original_bytes(self):
        self.control('headers')
        result = []
        worker = threading.Thread(target=lambda: result.append(self.get('/original.mp4?group=test')))
        worker.start()
        self.until(lambda: self.stats()['heldHeaders'] == 1)
        self.assertEqual(result, [])
        self.control('good')
        worker.join(3)
        self.assertEqual(result[0][2], self.data)
        self.until(lambda: self.stats()['active'] == 0)
        self.assertEqual(self.stats()['completed'], 1)

    def test_body_hold_and_cancel_leave_no_active_request(self):
        self.control('body')
        c = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=3)
        c.request('GET', '/original.mp4?group=test')
        r = c.getresponse()
        self.assertEqual(r.read(1), self.data[:1])
        self.assertEqual(self.stats()['heldBody'], 1)
        r.close()
        c.close()
        self.until(lambda: self.stats()['active'] == 0)
        self.assertEqual(self.stats()['cancelled'], 1)

    def test_body_hold_release_preserves_range_without_duplicate_byte(self):
        self.control('body')
        c = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=3)
        c.request('GET', '/original.mp4?group=test', headers={'Range': 'bytes=31-65777'})
        r = c.getresponse()
        first = r.read(1)
        self.control('good')
        self.assertEqual(first+r.read(), self.data[31:65778])
        c.close()
        self.until(lambda: self.stats()['active'] == 0)


if __name__ == '__main__':
    unittest.main()
