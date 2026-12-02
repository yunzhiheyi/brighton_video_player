import 'dart:async';
import 'package:brighton_video_player/src/engine/feed_data_preload.dart';
import 'package:flutter_test/flutter_test.dart';
import '../feed/feed_test_support.dart';

void main() {
  Future<void> drain() async {
    for (var i = 0; i < 10; i++) {
      await flush();
    }
  }

  test(
    'at most three distant heads are loaded serially and completed heads are reused',
    () async {
      final calls = <String>[];
      var running = 0, peak = 0;
      final data = FeedDataPreload(
        allowed: () => true,
        load: (m, c) async {
          running++;
          if (running > peak) peak = running;
          calls.add(m.source.key.contentId);
          await flush();
          running--;
          return true;
        },
      );
      data.schedule(['a', 'b', 'c', 'd', 'e'].map(media));
      await drain();
      expect(calls, ['a', 'b', 'c']);
      expect(peak, 1);
      data.schedule(['b', 'c', 'd'].map(media));
      await drain();
      expect(calls, ['a', 'b', 'c', 'd']);
      await data.close();
    },
  );
  test(
    'selection cancellation drops old heads and close waits for lease cleanup',
    () async {
      final cancelled = Completer<void>(), cleanup = Completer<void>();
      final calls = <String>[];
      final data = FeedDataPreload(
        allowed: () => true,
        load: (m, c) async {
          calls.add(m.source.key.contentId);
          await c;
          cancelled.complete();
          await cleanup.future;
          return false;
        },
      );
      data.schedule(['a', 'b', 'c'].map(media));
      await flush();
      var closed = false;
      final closing = data.close().then((_) => closed = true);
      await cancelled.future;
      expect(closed, false);
      expect(calls, ['a']);
      cleanup.complete();
      await closing;
      expect(closed, true);
    },
  );
  test(
    'a data head promoted to selection finishes without starting stale successors',
    () async {
      final gate = Completer<bool>();
      final calls = <String>[];
      var cancelled = false;
      final data = FeedDataPreload(
        allowed: () => true,
        load: (m, c) async {
          calls.add(m.source.key.contentId);
          c.then((_) => cancelled = true);
          return gate.future;
        },
      );
      data.schedule(['a', 'b', 'c'].map(media));
      await flush();
      data.cancel(keep: media('a'));
      await flush();
      expect(cancelled, false);
      gate.complete(true);
      await drain();
      expect(calls, ['a']);
      expect((data.diagnostics['completed'] as List).length, 1);
      await data.close();
    },
  );
  test(
    'buffer deferral may resume; failed heads do not retry on progress pulses',
    () async {
      var permit = false;
      final calls = <String>[];
      final data = FeedDataPreload(
        allowed: () => true,
        load: (m, c) async {
          calls.add(m.source.key.contentId);
          if (!permit) return false;
          if (m.source.key.contentId == 'bad') {
            throw StateError('supply failed');
          }
          return true;
        },
      );
      data.schedule([media('a')]);
      await drain();
      permit = true;
      data.schedule([media('a'), media('bad')]);
      await drain();
      data.schedule([media('a'), media('bad')]);
      await drain();
      expect(calls, ['a', 'a', 'bad']);
      data.cancel(newSelection: false);
      data.schedule([media('bad')]);
      await drain();
      expect(calls, ['a', 'a', 'bad']);
      data.cancel();
      data.schedule([media('bad')]);
      await drain();
      expect(calls.last, 'bad');
      expect(calls.length, 4);
      await data.close();
    },
  );
}
