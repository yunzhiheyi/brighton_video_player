import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'feed_test_support.dart';

void main() {
  for (final background in [false, true]) {
    test(
      'healthy current item resumes neighbour preload after cancelled same-item selection, background=$background',
      () async {
        final playback = FakePlayback();
        final feed = controller(playback, (_) async => page(['a', 'b']));
        await feed.initialize();
        await flush();
        final pending = Completer<bool>();
        playback.selecting = (_) => pending.future;
        final selection = feed.select(0, force: true);
        await flush();
        expect(feed.switching, true);
        expect(playback.activeItemId, 'a');
        if (background) {
          await feed.suspend();
          await feed.foreground();
        } else {
          await feed.setPlaying(false);
        }
        playback.selecting = null;
        await feed.setPlaying(true);
        pending.complete(false);
        await selection;
        await Future<void>.delayed(const Duration(milliseconds: 160));
        try {
          expect(playback.selections, ['a', 'a']);
          expect(feed.playbackError, isNull);
          expect(playback.playingIntent, true);
          expect(playback.warms, contains('b'));
        } finally {
          await feed.close();
          feed.dispose();
        }
      },
    );
  }
}
