import unittest
from types import SimpleNamespace

from probe_qiniu_complete_range import response_headers, validate


class CompleteRangeContractTest(unittest.TestCase):
    def setUp(self):
        self.args = SimpleNamespace(
            node_ip="154.41.93.241", total_bytes=4370123,
            etag='"expected"', sha256="a" * 64,
        )
        self.metrics = {
            "http_code": 206, "http_version": "2",
            "remote_ip": self.args.node_ip, "size_download": 1048576,
        }
        self.headers = {
            "content-range": "bytes 0-1048575/4370123", "etag": self.args.etag,
        }

    def check(self, code=0, metrics=None, headers=None, size=1048576, digest=None):
        return all(validate(
            code, self.metrics if metrics is None else metrics,
            self.headers if headers is None else headers, size,
            self.args.sha256 if digest is None else digest, self.args,
        ).values())

    def test_complete_validated_prefix_is_accepted(self):
        self.assertTrue(self.check())

    def test_finished_headers_do_not_prove_body_completion(self):
        self.assertFalse(self.check(size=10000))
        self.assertFalse(self.check(code=18))
        self.assertFalse(self.check(metrics={**self.metrics, "size_download": 10000}))

    def test_wrong_range_etag_or_digest_is_rejected(self):
        self.assertFalse(self.check(headers={**self.headers, "content-range": "bytes 1-1048576/4370123"}))
        self.assertFalse(self.check(headers={**self.headers, "etag": '"changed"'}))
        self.assertFalse(self.check(digest="b" * 64))

    def test_changed_endpoint_or_protocol_is_rejected(self):
        self.assertFalse(self.check(metrics={**self.metrics, "remote_ip": "192.0.2.1"}))
        self.assertFalse(self.check(metrics={**self.metrics, "http_version": "1.1"}))

    def test_ignored_range_is_rejected(self):
        self.assertFalse(self.check(metrics={**self.metrics, "http_code": 200}))

    def test_only_final_response_support_headers_are_exported(self):
        raw = 'HTTP/1.1 100 Continue\r\n\r\nHTTP/2 206\r\nETag: "expected"\r\nX-Qnm-Cache: Hit\r\nSet-Cookie: private\r\n\r\n'
        self.assertEqual(response_headers(raw), {"etag": '"expected"', "x-qnm-cache": "Hit"})


if __name__ == "__main__":
    unittest.main()
