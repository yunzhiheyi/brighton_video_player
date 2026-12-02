import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter_test/flutter_test.dart';

ResourceKey resource({
  String scope = 'public',
  String version = 'v1',
  String rendition = 'original',
}) => ResourceKey(
  tenant: 'demo',
  permissionScope: scope,
  contentId: 'video-1',
  assetVersion: version,
  rendition: rendition,
);

void main() {
  test('strict HTTPS policy rejects host headers on cleartext URLs only', () {
    final key = resource();
    expect(
      () => MediaSource(
        key: key,
        uri: Uri.parse('http://cdn.example/v'),
        headers: {'Authorization': 'secret'},
        allowInsecureHeaders: false,
      ),
      throwsArgumentError,
    );
    expect(
      MediaSource(
        key: key,
        uri: Uri.parse('https://cdn.example/v'),
        headers: {'Authorization': 'secret'},
        allowInsecureHeaders: false,
      ).headers['authorization'],
      'secret',
    );
    expect(
      MediaSource(
        key: key,
        uri: Uri.parse('http://127.0.0.1/v'),
        allowInsecureHeaders: false,
      ).headers,
      isEmpty,
    );
    expect(
      MediaSource(
        key: key,
        uri: Uri.parse('http://cdn.example/v'),
        headers: {'X-Local': 'legacy'},
      ).headers,
      isNotEmpty,
    );
  });

  test('resource identity excludes byte intervals and URL signatures', () {
    final key = resource();
    final first = MediaSource(
      key: key,
      uri: Uri.parse('https://cdn.example/a?token=one'),
    );
    final second = MediaSource(
      key: key,
      uri: Uri.parse('https://cdn.example/a?token=two'),
    );
    expect(first.key, second.key);
    expect(first.requestFingerprint, isNot(second.requestFingerprint));
    expect(
      CacheSpan(resource: key, range: ByteRange(0, 10)).resource,
      CacheSpan(resource: key, range: ByteRange(10, 20)).resource,
    );
  });
  test('permission, version and rendition separate byte identities', () {
    expect(resource(), isNot(resource(scope: 'user-2')));
    expect(resource(), isNot(resource(version: 'v2')));
    expect(resource(), isNot(resource(rendition: '720p')));
    expect(resource().digest, hasLength(64));
    expect(resource(), resource());
    expect(resource().hashCode, resource().hashCode);
    expect(
      () => ResourceKey(
        tenant: '',
        permissionScope: 'public',
        contentId: '1',
        assetVersion: '1',
      ),
      throwsArgumentError,
    );
  });
  test('ranges are half-open and validated', () {
    expect(ByteRange(2, 8).header, 'bytes=2-7');
    expect(ByteRange(2, 8).length, 6);
    expect(ByteRange(2, 8).contains(ByteRange(3, 4)), isTrue);
    expect(ByteRange(2, 8).overlaps(ByteRange(8, 10)), isFalse);
    expect(() => ByteRange(-1, 2), throwsArgumentError);
    expect(() => ByteRange(2, 2), throwsArgumentError);
  });
  test('URL expiry does not revoke independently authorized cached bytes', () {
    final now = DateTime.utc(2026, 11, 28);
    final source = MediaSource(
      key: resource(),
      uri: Uri.parse('https://cdn.example/a'),
      requestExpiresAt: now,
      accessExpiresAt: now.add(const Duration(hours: 1)),
    );
    source.checkAccess(now);
    expect(() => source.checkRequest(now), throwsA(isA<MediaRequestExpired>()));
    expect(
      () => source.checkAccess(now.add(const Duration(hours: 1))),
      throwsA(isA<MediaAccessExpired>()),
    );
  });
  test('unverified URL and weak ETag cannot enable durable reuse', () {
    final source = MediaSource(
      key: resource(),
      uri: Uri.parse('https://cdn.example/a'),
    );
    expect(source.mayPersist, isFalse);
    expect(
      () =>
          MediaSource(key: resource(), uri: source.uri, expectedETag: 'W/"x"'),
      throwsArgumentError,
    );
    expect(isStrongETag('"qiniu-etag"'), isTrue);
    expect(isStrongETag('etag'), isFalse);
  });
  test('headers are immutable, case-normalized and credential-sensitive', () {
    final headers = {'Authorization': 'Bearer a'};
    final first = MediaSource(
      key: resource(),
      uri: Uri.parse('https://cdn.example/a'),
      headers: headers,
    );
    headers['Authorization'] = 'Bearer b';
    expect(first.headers['authorization'], 'Bearer a');
    final second = MediaSource(
      key: resource(),
      uri: first.uri,
      headers: headers,
    );
    expect(first.requestFingerprint, isNot(second.requestFingerprint));
    expect(() => first.headers['x'] = 'y', throwsUnsupportedError);
    expect(
      () => MediaSource(
        key: resource(),
        uri: first.uri,
        headers: {'range': 'bytes=9-'},
      ),
      throwsArgumentError,
    );
    expect(
      () => MediaSource(
        key: resource(),
        uri: first.uri,
        headers: {'x': 'a\r\nb'},
      ),
      throwsArgumentError,
    );
    expect(
      () => MediaSource(
        key: resource(),
        uri: first.uri,
        headers: {'X': 'a', 'x': 'b'},
      ),
      throwsArgumentError,
    );
    expect(
      () => MediaSource(
        key: resource(),
        uri: Uri.parse('https://user:secret@cdn.example/a'),
      ),
      throwsArgumentError,
    );
  });

  group('HTTP range response validation', () {
    RangeResponseInfo check({
      int status = 206,
      Map<String, String> headers = const {},
      int start = 10,
      int end = 20,
      String? expected,
    }) => validateRangeResponse(
      statusCode: status,
      headers: {
        'content-range': 'bytes 10-19/100',
        'content-length': '10',
        'content-type': 'video/mp4',
        ...headers,
      },
      requested: ByteRange(start, end),
      expectedETag: expected,
    );
    test('206 validates range and length', () {
      final info = check();
      expect(info.range, ByteRange(10, 20));
      expect(info.totalLength, 100);
      expect(info.rangeIgnored, isFalse);
    });
    test('a short range is accepted only at EOF', () {
      expect(
        check(
          end: 30,
          headers: {'content-range': 'bytes 10-19/20'},
        ).totalLength,
        20,
      );
      expect(() => check(end: 30), throwsA(isA<RangeProtocolException>()));
    });
    for (final headers in [
      {'content-range': 'bytes 0-9/100'},
      {'content-range': 'bytes 10-20/100'},
      {'content-range': 'bytes 10-19/*'},
      {'content-range': 'bytes 10-100/100'},
      {'content-length': '9'},
      {'content-length': 'bad'},
      {'content-encoding': 'gzip'},
      {'content-type': 'text/html'},
      {'content-type': 'application/json'},
      {'content-type': 'application/vnd.apple.mpegurl'},
      {'content-type': 'application/x-mpegurl'},
      {'content-type': 'application/dash+xml'},
      {'content-type': 'multipart/byteranges'},
    ]) {
      test('rejects invalid representation $headers', () {
        expect(
          () => check(headers: headers),
          throwsA(isA<RangeProtocolException>()),
        );
      });
    }
    test('206 may omit content-length with a valid content-range', () {
      expect(
        validateRangeResponse(
          statusCode: 206,
          headers: {'content-range': 'bytes 0-3/10'},
          requested: ByteRange(0, 4),
        ).range.length,
        4,
      );
    });
    test('ignored Range 200 always begins at zero', () {
      final info = validateRangeResponse(
        statusCode: 200,
        headers: {'content-length': '100'},
        requested: ByteRange(0, 4),
      );
      expect(info.range, ByteRange(0, 4));
      expect(info.rangeIgnored, isTrue);
      expect(
        () => validateRangeResponse(
          statusCode: 200,
          headers: {'content-length': '100'},
          requested: ByteRange(10, 20),
        ),
        throwsA(isA<RangeNotSupported>()),
      );
    });
    test('200 without a known complete size is an explicit fallback', () {
      expect(
        () => validateRangeResponse(
          statusCode: 200,
          headers: {},
          requested: ByteRange(0, 4),
        ),
        throwsA(isA<RangeProtocolException>()),
      );
    });
    test('416 preserves reported object size', () {
      expect(
        () => validateRangeResponse(
          statusCode: 416,
          headers: {'content-range': 'bytes */10'},
          requested: ByteRange(10, 20),
        ),
        throwsA(
          isA<RangeNotSatisfiable>().having((e) => e.totalLength, 'total', 10),
        ),
      );
    });
    test(
      'weak, missing or changed validators cannot satisfy an expected ETag',
      () {
        for (final etag in ['"v2"', 'W/"v1"']) {
          expect(
            () => check(expected: '"v1"', headers: {'etag': etag}),
            throwsA(isA<RepresentationChanged>()),
          );
        }
        expect(
          () => check(expected: '"v1"'),
          throwsA(isA<RepresentationChanged>()),
        );
      },
    );
    test('redirect and server errors are explicit failures', () {
      for (final status in [301, 302, 403, 404, 500, 503]) {
        expect(
          () => check(status: status),
          throwsA(isA<RangeProtocolException>()),
        );
      }
    });
  });
}
