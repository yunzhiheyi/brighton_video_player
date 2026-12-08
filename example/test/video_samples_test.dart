import 'package:flutter_test/flutter_test.dart';

import 'package:brighton_video_player_example/video_samples.dart';

void main() {
  test('native size metadata is preserved and rejects invalid lengths', () {
    final samples = decodeVideoSamples(
      '[{"url":"https://cdn.example/a.mp4","contentLength":1234}]',
    );
    expect(samples.single.contentLength, 1234);
    for (final size in ['0', '-1', '1.2', '536870913', '"1234"']) {
      expect(
        () => decodeVideoSamples(
          '[{"url":"https://cdn.example/a.mp4","contentLength":$size}]',
        ),
        throwsFormatException,
      );
    }
  });
  test('sample URLs preserve signatures and deduplicate exact duplicates', () {
    final rows = decodeVideoSamples('''[
      {"id":"a", "title":"Home A", "url":"https://cdn.example/a?token=a%2Fb&t=1"},
      {"id":"b", "url":"https://cdn.example/a?token=a%2Fb&t=1"},
      {"id":"c", "url":"https://cdn.example/a?token=renewed"}
    ]''');
    expect(rows, hasLength(2));
    expect(rows.first.url, 'https://cdn.example/a?token=a%2Fb&t=1');
    expect(() => rows.clear(), throwsUnsupportedError);
  });
  test(
    'invalid catalogue data fails clearly instead of opening another resource',
    () {
      for (final value in [
        '{}',
        '[{}]',
        '[{"url":"file:///tmp/a.mp4"}]',
        '[{"url":"https://user:secret@cdn.example/a"}]',
        '[{"id":"a","url":"https://cdn.example/a"},{"id":"a","url":"https://cdn.example/b"}]',
      ]) {
        expect(() => decodeVideoSamples(value), throwsFormatException);
      }
    },
  );
  test('optional posterAsset metadata is preserved when present', () {
    final uri = Uri(scheme: 'https', host: 'cdn.example', path: '/v7.mp4');
    final samples = decodeVideoSamples(
      '[{"id":"v7","url":"$uri","posterAsset":"assets/douyin-qiniu-7-cover.jpg"}]',
    );
    expect(samples.single.posterAsset, 'assets/douyin-qiniu-7-cover.jpg');
  });
}
