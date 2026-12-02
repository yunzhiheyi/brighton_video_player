import 'package:brighton_video_player/brighton_feed.dart';
import 'package:flutter_test/flutter_test.dart';

import 'feed_test_support.dart';

class _CountingPlayback extends FakePlayback {
  final heads = <String>[];
  var running = 0, peak = 0;
  @override
  Future<bool> prefetchData(
    BrightonFeedMedia media,
    Future<void> cancelled,
  ) async {
    running++;
    if (running > peak) peak = running;
    heads.add(media.source.key.contentId);
    await flush();
    running--;
    return true;
  }
}

void main() {
  test('progress pulses cannot expand a three-target data window', () async {
    final playback = _CountingPlayback();
    final feed = controller(
      playback,
      (_) async => page(['a', 'b', 'c', 'd', 'e', 'f', 'g']),
    );
    try {
      await feed.initialize();
      for (var i = 0; i < 15; i++) {
        await flush();
      }
      expect(playback.heads.length, 3);
      for (var pulse = 1; pulse <= 10; pulse++) {
        playback.progress.value = BrightonFeedProgress(
          itemId: 'a',
          position: Duration(milliseconds: pulse * 250),
          duration: const Duration(seconds: 60),
          playing: true,
        );
        await flush();
      }
      expect(playback.heads.length, 3);
      expect(playback.heads.toSet().length, 3);
      expect(playback.peak, 1);
      expect(playback.heads, isNot(contains('a')));
    } finally {
      await feed.close();
      feed.dispose();
    }
  });
}
