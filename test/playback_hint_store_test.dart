import 'dart:io';
import 'dart:convert';
import 'package:brighton_video_player/src/playback_hint_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  late File file;
  late PlaybackHintStore store;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('brighton-hints-');
    file = File('${root.path}/hints.json');
    store = PlaybackHintStore(file, segmentBytes: 2000000);
  });
  tearDown(() async => root.delete(recursive: true));
  test(
    'new store restores bounded hash-only hints and latest clear wins queued writes',
    () async {
      final keys = List.generate(
        140,
        (i) => i.toRadixString(16).padLeft(64, '0'),
      );
      await store.save(keys);
      final restarted = PlaybackHintStore(file, segmentBytes: 2000000);
      expect(await restarted.load(), keys.sublist(12));
      final writes = [
        store.save(['a' * 64]),
        store.save(['b' * 64]),
        store.save([]),
      ];
      await Future.wait(writes);
      expect(await restarted.load(), isEmpty);
      expect(await File('${file.path}.tmp').exists(), isFalse);
    },
  );
  test(
    'wrong segment configuration, malformed and oversized data are misses',
    () async {
      await store.save(['a' * 64]);
      expect(
        await PlaybackHintStore(file, segmentBytes: 1000000).load(),
        isEmpty,
      );
      for (final content in [
        '{bad',
        ' ' * 16385,
        jsonEncode({
          'schema': 1,
          'segmentBytes': 2000000,
          'keys': ['private URL'],
        }),
      ]) {
        await file.writeAsString(content);
        expect(await store.load(), isEmpty);
      }
    },
  );
  test('unwritable optional hints never fail the cache caller', () async {
    await Directory(file.path).create();
    await store.save(['a' * 64]);
    expect(await store.load(), isEmpty);
  });
}
