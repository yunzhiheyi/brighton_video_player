import 'dart:async';

import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late FeedWorkQueue queue;
  late Future<void> tail;
  Future<void> enqueue(Future<void> Function() action) =>
      tail = tail.then((_) => action());
  setUp(() {
    tail = Future.value();
    queue = FeedWorkQueue(enqueue: enqueue);
  });

  test('only the latest pending selection acquires resources', () async {
    final ran = <int>[];
    final skipped = <int>[];
    final futures = [
      for (var i = 0; i < 100; i++)
        queue.submit<int>(
          FeedWorkKind.selection,
          (_) async {
            ran.add(i);
            return i;
          },
          onSkipped: () {
            skipped.add(i);
            return -1;
          },
        ),
    ];
    expect(queue.pendingCount, 1);
    expect((await Future.wait(futures)).last, 99);
    expect(ran, [99]);
    expect(skipped.length, 99);
  });

  test(
    'an acknowledged selection does not discard immediate neighbour warm',
    () async {
      await queue.submit<void>(
        FeedWorkKind.selection,
        (_) async {},
        onSkipped: () {},
      );
      expect(queue.hasSelection, isFalse);
      var warmed = false;
      await queue.submit<void>(FeedWorkKind.prediction, (_) async {
        warmed = true;
      }, onSkipped: () {});
      expect(warmed, isTrue);
    },
  );

  test(
    'cancellation wakes initialization but disposal remains a barrier',
    () async {
      final started = Completer<void>();
      final release = Completer<void>();
      final oldOrigin = Completer<void>();
      final order = <String>[];
      final old = queue.submit<int>(FeedWorkKind.prediction, (work) async {
        started.complete();
        try {
          await work.wait(oldOrigin.future);
        } finally {
          order.add('retiring');
          await release.future;
          order.add('released');
        }
        return 1;
      }, onSkipped: () => -1);
      await started.future;
      final next = queue.submit<int>(FeedWorkKind.selection, (_) async {
        order.add('latest');
        return 2;
      }, onSkipped: () => -1);
      await Future<void>.delayed(Duration.zero);
      expect(order, ['retiring']);
      release.complete();
      expect(await old, -1);
      expect(await next, 2);
      expect(order, ['retiring', 'released', 'latest']);
      // A failed obsolete operation still has an error owner after cancellation.
      oldOrigin.completeError(StateError('late origin error'));
      await Future<void>.delayed(Duration.zero);
    },
  );

  test('prediction cannot cancel an unfinished selected target', () async {
    final started = Completer<void>();
    final ready = Completer<int>();
    final selected = queue.submit<int>(FeedWorkKind.selection, (work) async {
      started.complete();
      return work.wait(ready.future);
    }, onSkipped: () => -1);
    await started.future;
    final predicted = await queue.submit<int>(FeedWorkKind.prediction, (
      _,
    ) async {
      fail('prediction must not run');
    }, onSkipped: () => -1);
    expect(predicted, -1);
    expect(queue.hasSelection, isTrue);
    ready.complete(7);
    expect(await selected, 7);
  });

  test('queued pause control runs before the replacement selection', () async {
    final started = Completer<void>();
    final order = <String>[];
    final old = queue.submit<void>(FeedWorkKind.prediction, (work) async {
      started.complete();
      await work.wait(Completer<void>().future);
    }, onSkipped: () {});
    await started.future;
    queue.cancel();
    final pause = enqueue(() async => order.add('pause'));
    final next = queue.submit<void>(FeedWorkKind.selection, (_) async {
      order.add('select');
    }, onSkipped: () {});
    await Future.wait([old, pause, next]);
    expect(order, ['pause', 'select']);
  });

  test(
    'an unstarted drain cannot move a later selection ahead of pause',
    () async {
      final order = <String>[];
      final old = queue.submit<void>(FeedWorkKind.selection, (_) async {
        fail('cancelled selection must not acquire');
      }, onSkipped: () {});
      queue.cancel();
      final pause = enqueue(() async => order.add('pause'));
      final latest = queue.submit<void>(FeedWorkKind.selection, (_) async {
        order.add('latest');
      }, onSkipped: () {});
      await Future.wait([old, pause, latest]);
      expect(order, ['pause', 'latest']);
    },
  );

  test(
    'close cancels active and pending work without starting pending IO',
    () async {
      final started = Completer<void>();
      final old = queue.submit<void>(FeedWorkKind.prediction, (work) async {
        started.complete();
        await work.wait(Completer<void>().future);
      }, onSkipped: () {});
      await started.future;
      final pending = queue.submit<void>(FeedWorkKind.selection, (_) async {
        fail('closed selection must not acquire');
      }, onSkipped: () {});
      queue.cancel();
      await Future.wait([old, pending]);
      expect(queue.pendingCount, 0);
    },
  );

  test(
    'enqueue failures settle the pending result instead of losing it',
    () async {
      final broken = FeedWorkQueue(
        enqueue: (_) => Future.error(StateError('release failed')),
      );
      await expectLater(
        broken.submit<void>(
          FeedWorkKind.selection,
          (_) async {},
          onSkipped: () {},
        ),
        throwsStateError,
      );
      expect(broken.pendingCount, 0);
    },
  );
}
