import 'dart:async';

import 'package:brighton_video_player/brighton_feed.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import 'feed_test_support.dart';

class _TimedPlayback extends FakePlayback {
  Duration budget = const Duration(seconds: 12);
  final limits = <Duration>[];
  @override
  Duration get selectionTimeout => budget;

  @override
  Future<bool> selectWithin(
    String itemId,
    BrightonFeedMedia media,
    Duration timeout,
  ) {
    limits.add(timeout);
    return select(
      itemId,
      media,
    ).timeout(timeout, onTimeout: () => throw const FeedSupplyFailure());
  }
}

void main() {
  test(
    'a twelve-second source failure cannot restart another twelve seconds',
    () async {
      final playback = _TimedPlayback();
      final feed = controller(playback, (_) async => page(['a', 'b']));
      await feed.initialize();
      await flush();
      playback.selecting = (_) => Future<bool>.delayed(
        const Duration(seconds: 12),
        () => throw const FeedSupplyFailure(),
      );
      final watch = Stopwatch()..start();
      await feed.select(1);
      final elapsed = watch.elapsedMilliseconds;
      // This is a real timer reproduction, not a claimed native first-frame test.
      // ignore: avoid_print
      print(
        'BRIGHTON_SELECTION_BUDGET elapsedMs=$elapsed attempts=${playback.selections.where((id) => id == 'b').length}',
      );
      expect(feed.playbackError, isA<FeedSupplyFailure>());
      expect(feed.switching, false);
      expect(elapsed, lessThan(14000));
      expect(playback.selections.where((id) => id == 'b'), hasLength(1));
      await feed.close();
      feed.dispose();
    },
  );

  test(
    'an early transient failure recovers within the original budget',
    () async {
      final playback = _TimedPlayback()..budget = const Duration(seconds: 1);
      final feed = controller(playback, (_) async => page(['a', 'b']));
      await feed.initialize();
      var attempts = 0;
      playback.limits.clear();
      playback.selecting = (_) async {
        await Future<void>.delayed(const Duration(milliseconds: 40));
        if (++attempts == 1) throw const FeedSupplyFailure();
        return true;
      };
      await feed.select(1);
      expect(feed.playbackError, isNull);
      expect(playback.activeItemId, 'b');
      expect(feed.selectedRecoveryAttempts, 1);
      expect(playback.limits, hasLength(2));
      expect(playback.limits.last, lessThan(const Duration(milliseconds: 750)));
      await feed.close();
      feed.dispose();
    },
  );

  test('a hung second attempt only receives the remaining budget', () async {
    final playback = _TimedPlayback()
      ..budget = const Duration(milliseconds: 800);
    final feed = controller(playback, (_) async => page(['a', 'b']));
    await feed.initialize();
    var attempts = 0;
    final late = Completer<bool>();
    playback.limits.clear();
    playback.selecting = (_) async {
      if (++attempts == 1) throw const FeedSupplyFailure();
      return late.future;
    };
    final watch = Stopwatch()..start();
    await feed.select(1);
    expect(watch.elapsedMilliseconds, lessThan(1000));
    expect(feed.playbackError, isA<FeedSupplyFailure>());
    expect(playback.limits, hasLength(2));
    expect(playback.limits.last, lessThan(const Duration(milliseconds: 600)));
    late.complete(false);
    await feed.close();
    feed.dispose();
  });
}
