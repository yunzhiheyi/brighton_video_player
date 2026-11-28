import 'package:flutter_test/flutter_test.dart';

import 'package:brighton_video_player_example/video_samples.dart';

void main() {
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
}
