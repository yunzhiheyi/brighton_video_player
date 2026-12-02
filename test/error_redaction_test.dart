import 'package:brighton_video_player/src/error_redaction.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final url in [
    'https://user:password@cdn.example/private/video.mp4?unknown=secret#secret',
    'http://127.0.0.1:9999/capability-secret/media.mp4',
    r'https:\/\/cdn.example\/video.mp4?token=secret',
  ]) {
    test('diagnostics redact credentials in $url', () {
      final safe = redactVideoError(
        'HTTP 403; URL: $url; native code -12660',
        sourceUrl: 'https://cdn.example/video.mp4',
      );
      expect(safe, isNot(contains('secret')));
      expect(safe, isNot(contains('password')));
      expect(safe, isNot(contains('video.mp4')));
      expect(safe, contains('403'));
      expect(safe, contains('-12660'));
      expect(safe, contains('[redacted]'));
    });
  }
  test('diagnostics redact unconfigured sensitive header fields', () {
    final safe = redactVideoError(
      'HTTP 403\nAuthorization: Bearer header-secret\n'
      'Cookie=session=cookie-secret\n"X-Api-Key": "key-secret"\n'
      'Set-Cookie: session=server-secret\ncode=-12660',
      sourceUrl: 'invalid source',
    );
    expect(safe, isNot(contains('-secret')));
    expect(safe, contains('403'));
    expect(safe, contains('-12660'));
  });
  test('diagnostics redact separately echoed configured credentials', () {
    final safe = redactVideoError(
      'Denied: header-secret cookie-secret query-secret api%20secret',
      sourceUrl: 'https://cdn.example/video.mp4?token=query-secret',
      headers: {
        'Authorization': 'Bearer header-secret',
        'Cookie': 'session=cookie-secret',
        'X-Api-Key': 'api secret',
      },
    );
    expect(safe, 'Denied: [redacted] [redacted] [redacted] [redacted]');
  });
  test(
    'diagnostics preserve ordinary native failures and malformed sources',
    () {
      const error = 'OSStatus error -12660; HTTP 403';
      for (final source in [
        'https://[invalid',
        'https://cdn.example/?token=%FF',
      ]) {
        expect(redactVideoError(error, sourceUrl: source), error);
      }
    },
  );
}
