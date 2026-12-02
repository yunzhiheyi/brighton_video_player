import json
import io
import struct
import tempfile
import unittest
from pathlib import Path
from urllib.error import HTTPError, URLError
from unittest.mock import patch

from collect_housebell_samples import LIMIT, extract_samples, has_mp4_brand, main, probe, allowed_media_url, MediaRedirects


class Response(io.BytesIO):
    def __init__(self, body, status=206, headers=None):
        super().__init__(body)
        self.status = status
        self.headers = headers or {}


class CollectorTests(unittest.TestCase):
    def test_verification_limits_initial_and_redirect_hosts(self):
        from urllib.request import Request
        allowed = {'cdn.example'}
        self.assertTrue(allowed_media_url('https://cdn.example/video.mp4', allowed))
        self.assertFalse(allowed_media_url('https://cdn.example.other/video.mp4', allowed))
        self.assertFalse(allowed_media_url('https://user:pass@cdn.example/v', allowed))
        row = {'url': 'https://elsewhere.example/video.mp4'}
        with patch('collect_housebell_samples._open_media') as opened:
            self.assertFalse(probe(row, allowed_hosts=allowed)['verified'])
            opened.assert_not_called()
        with self.assertRaises(URLError):
            MediaRedirects(allowed).redirect_request(Request('https://cdn.example/v'),
                None, 302, 'Found', {}, 'https://elsewhere.example/v')

    def test_verify_without_allowlist_preserves_existing_samples(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'samples.json'
            output.write_text('existing')
            page = Path(directory) / 'page.html'
            page.write_text('<video src="https://cdn.example/a.mp4"></video>')
            with patch('sys.argv', ['collector', '--html', str(page), '--verify', '--output', str(output)]), \
                    patch('collect_housebell_samples._open_media') as opened, \
                    patch('sys.stderr', new_callable=io.StringIO):
                self.assertEqual(main(), 2)
            opened.assert_not_called()
            self.assertEqual(output.read_text(), 'existing')

    def test_multiple_json_documents_preserve_nuxt_video_title_and_poster(self):
        # Real pages put JSON-LD ahead of Nuxt and use extensionless IPFS URLs.
        # Separate parses must not share a visited-id set.
        table = [{"video_list": 1}, [2],
            {"videoTitle": 3, "videoUrl": 4, "videoCoverUrl": 5},
            "Leedon Green", "https://cdn.example/ipfs/Video",
            "https://cdn.example/cover.jpg"]
        page = '<script type="application/ld+json">{"@type":"WebPage","name":"Tours"}</script>'
        page += '<script id="__NUXT_DATA__" type="application/json">' + json.dumps(table) + '</script>'
        rows = extract_samples(page)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]['title'], 'Leedon Green')
        self.assertEqual(rows[0]['posterUrl'], table[5])
        self.assertEqual(rows[0]['url'], table[4])

    def test_video_list_does_not_probe_agent_links_as_extensionless_media(self):
        page = '<script type="application/json">' + json.dumps({'video_list': [{
            'agentVo': {'contactUrl': 'https://contact.example/agent'},
            'videoVo': {'videoTitle': 'Home', 'videoUrl': 'https://cdn.example/ipfs/Video'}
        }]}) + '</script>'
        self.assertEqual([row['url'] for row in extract_samples(page)],
            ['https://cdn.example/ipfs/Video'])

    def test_challenge_reports_blocker_without_replacing_existing_samples(self):
        error = HTTPError('https://example.com/?token=secret', 403,
            'secret response text', {'cf-mitigated': 'challenge'},
            io.BytesIO(b'private challenge body'))
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory) / 'samples.json'
            original = '{"VIDEO_SAMPLES":"existing verified samples"}\n'
            output.write_text(original)
            with patch('sys.argv', ['collector', '--verify', '--output', str(output)]), \
                    patch('collect_housebell_samples.urlopen', side_effect=error), \
                    patch('sys.stderr', new_callable=io.StringIO) as messages:
                self.assertEqual(main(), 2)
            self.assertEqual(output.read_text(), original)
            report = output.with_suffix('.report.json').read_text()
            self.assertEqual(json.loads(report)['failure'], {
                'kind': 'cloudflare_challenge', 'errorType': 'HTTPError',
                'httpStatus': 403})
            self.assertEqual(json.loads(report)['verifiedCount'], 0)
            self.assertNotIn('secret', report + messages.getvalue())
            self.assertTrue(error.fp.closed)

    def test_other_read_failures_are_distinct_from_a_site_challenge(self):
        failures = [URLError('private proxy details'),
            HTTPError('https://example.com/?token=secret', 403,
                'private proxy details', None, io.BytesIO())]
        for error in failures:
            with self.subTest(error=type(error).__name__), \
                    tempfile.TemporaryDirectory() as directory:
                output = Path(directory) / 'samples.json'
                with patch('sys.argv', ['collector', '--output', str(output)]), \
                        patch('collect_housebell_samples.urlopen', side_effect=error), \
                        patch('sys.stderr', new_callable=io.StringIO) as messages:
                    self.assertEqual(main(), 2)
                self.assertFalse(output.exists())
                report = output.with_suffix('.report.json').read_text()
                self.assertEqual(json.loads(report)['failure']['kind'], 'page_read_failed')
                self.assertNotIn('private proxy details', report + messages.getvalue())
                self.assertNotIn('secret', report + messages.getvalue())

    def test_nuxt_references_preserve_signed_extensionless_media(self):
        table = [{"videos": 1}, [2, 7],
            {"title": 3, "videoUrl": 4, "posterUrl": 5, "url": 6},
            "A home", "https://cdn.example/ipfs/QmVideo?token=a%2Fb&expires=10",
            "https://cdn.example/cover.jpg", "https://site.example/property/1",
            {"title": 8, "videoUrl": 4}, "Duplicate URL"]
        page = '<script id="__NUXT_DATA__" type="application/json">' + json.dumps(table) + '</script>'
        rows = extract_samples(page)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]['url'], table[4])
        self.assertFalse(rows[0]['verified'])
        self.assertEqual(rows[0]['cdnVendor'], 'unknown')

    def test_native_video_jsonld_and_escaped_config(self):
        page = '''<video poster="https://cdn.example/a.jpg" src="https://cdn.example/a.mp4?token=x&amp;t=1"></video>
        <script type="application/ld+json">{"@type":"VideoObject","name":"B", "contentUrl":"https://cdn.example/ipfs/B"}</script>
        <script>const src="https:\\/\\/cdn.example\\/c.mp4";</script>'''
        urls = [row['url'] for row in extract_samples(page)]
        self.assertEqual(urls, ['https://cdn.example/a.mp4?token=x&t=1',
            'https://cdn.example/ipfs/B', 'https://cdn.example/c.mp4'])

    def test_covers_video_frames_and_property_links_are_excluded(self):
        page = '<script type="application/json">' + json.dumps({
            'title': 'Property', 'videoCover': 'https://cdn.example/a.mp4?vframe/jpg/offset/1',
            'posterUrl': 'https://cdn.example/cover.jpg',
            'url': 'https://site.example/property/1',
            'videoUrl': 'javascript:alert(1)', 'sourceUrl': 'https://['}) + '</script>'
        self.assertEqual(extract_samples(page), [])

    def test_recursive_hydration_and_malformed_scripts_do_not_execute_code(self):
        page = '<script id="__NUXT_DATA__" type="application/json">[{"self":0,"videoUrl":1},"https://cdn.example/x.mp4"]</script>'
        self.assertEqual(len(extract_samples(page)), 1)
        self.assertEqual(extract_samples('<script type="application/json">alert(1)</script>'), [])

    def test_mp4_brand_requires_a_complete_ftyp_box(self):
        valid = struct.pack('>I', 24) + b'ftypisom' + bytes(4) + b'isommp42'
        self.assertTrue(has_mp4_brand(valid))
        self.assertFalse(has_mp4_brand(b'<html>not media</html>'))
        self.assertFalse(has_mp4_brand(valid[:16]))
        self.assertFalse(has_mp4_brand(struct.pack('>I', 16) + b'ftypqt  ' + bytes(4)))

    def test_probe_requires_exact_206_bytes_and_a_real_mp4_brand(self):
        body = struct.pack('>I', 24) + b'ftypisom' + bytes(4) + b'isommp42'
        row = {'url': 'https://cdn.example/a?token=a%2Fb', 'cdnVendor': 'unknown'}
        response = Response(body, headers={'Content-Range': 'bytes 0-23/24',
            'ETag': '"v1"', 'X-Reqid': 'observed'})
        with patch('collect_housebell_samples._open_media', return_value=response) as opened:
            probe(row)
        self.assertTrue(row['verified'])
        self.assertEqual(row['totalBytes'], 24)
        self.assertEqual(row['contentLength'], 24)
        self.assertEqual(row['cdnVendor'], 'unknown')
        request = opened.call_args.args[0]
        self.assertEqual(request.full_url, row['url'])
        self.assertEqual(request.get_header('Range'), f'bytes=0-{LIMIT - 1}')
        self.assertTrue(response.closed)

    def test_probe_closes_a_full_200_response_after_a_bounded_prefix(self):
        response = Response(bytes(LIMIT * 3), status=200,
            headers={'Content-Length': str(LIMIT * 3)})
        row = {'url': 'https://cdn.example/a.mp4'}
        with patch('collect_housebell_samples._open_media', return_value=response):
            probe(row)
        self.assertFalse(row['verified'])
        self.assertEqual(row['probeBytes'], LIMIT)
        self.assertTrue(response.closed)

    def test_206_with_truncated_html_or_encoded_bytes_is_not_verified(self):
        body = struct.pack('>I', 24) + b'ftypisom' + bytes(4) + b'isommp42'
        for data, headers in [(body[:12], {'Content-Range': 'bytes 0-23/24'}),
                (b'<html>not video</html>', {'Content-Range': 'bytes 0-21/22'}),
                (body, {'Content-Range': 'bytes 0-23/24', 'Content-Encoding': 'gzip'})]:
            row = {'url': 'https://cdn.example/a.mp4'}
            with patch('collect_housebell_samples._open_media', return_value=Response(data, headers=headers)):
                probe(row)
            self.assertFalse(row['verified'])


if __name__ == '__main__':
    unittest.main()
