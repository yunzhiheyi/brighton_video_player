import http.client
import socket
import tempfile
import threading
import time
import unittest
from pathlib import Path

from serve_cache_status_fixture import make_cache_server


class CacheStatusFixtureTest(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.TemporaryDirectory()
        Path(self.root.name, '02.mp4').write_bytes(b'original-fixture-bytes')
        self.server = make_cache_server(self.root.name, head_delay=2)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()
        self.root.cleanup()

    def wait(self, predicate):
        deadline = time.monotonic() + 1
        while time.monotonic() < deadline:
            with self.server.cache_lock:
                if predicate(self.server.cache_state):
                    return
            time.sleep(.01)
        self.fail('Fixture state did not converge')

    def test_cancelled_head_is_detected_before_response_delay(self):
        with self.server.cache_lock:
            self.server.cache_state['mode'] = 'headslow'
        client = socket.create_connection(self.server.server_address)
        try:
            client.sendall(b'HEAD /02.mp4 HTTP/1.1\r\nHost: localhost\r\n\r\n')
            self.wait(lambda s: s['activeHeads'] == 1)
        finally:
            client.close()
        self.wait(lambda s: s['activeHeads'] == 0 and s['cancelledHeads'] == 1)
        self.assertEqual(self.server.cache_state['completedHeads'], 0)

    def test_normal_head_remains_a_completed_request(self):
        client = http.client.HTTPConnection(*self.server.server_address, timeout=2)
        try:
            client.request('HEAD', '/02.mp4')
            response = client.getresponse()
            self.assertEqual(response.status, 200)
            self.assertEqual(int(response.getheader('Content-Length')), 22)
            response.read()
            self.wait(lambda s: s['completedHeads'] == 1)
            self.assertEqual(self.server.cache_state['cancelledHeads'], 0)
        finally:
            client.close()


if __name__ == '__main__':
    unittest.main()
