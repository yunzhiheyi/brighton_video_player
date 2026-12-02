import 'dart:async';
import 'package:brighton_video_player/brighton_feed.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter_test/flutter_test.dart';
import 'feed_test_support.dart';

void main() {
  test(
    'published items stay immutable and stable until metadata changes',
    () async {
      final playback = FakePlayback();
      final sourceItems = ['a', 'b', 'c'];
      var refreshes = 0;
      final feed = controller(playback, (request) async {
        if (request.isRefresh) {
          return page(
            ++refreshes == 1 ? sourceItems : ['new'],
            more: refreshes == 1,
          );
        }
        return page(['d']);
      }, loadAhead: 0);
      try {
        await feed.initialize();
        final first = feed.items;
        expect(feed.items, same(first));
        expect(() => first.add('external'), throwsUnsupportedError);
        sourceItems.add('external');
        await feed.setPlaying(false);
        expect(feed.items, same(first));
        expect(first, ['a', 'b', 'c']);
        await feed.loadMore();
        final appended = feed.items;
        expect(appended, ['a', 'b', 'c', 'd']);
        expect(first, ['a', 'b', 'c']);
        expect(() => appended[0] = 'external', throwsUnsupportedError);
        await feed.refresh();
        expect(feed.items, ['new']);
        expect(appended, ['a', 'b', 'c', 'd']);
        expect(feed.items, same(feed.items));
      } finally {
        await feed.close();
        feed.dispose();
      }
    },
  );
  for (final failureItem in ['a', 'b', 'none']) {
    test(
      'resume after interrupted retry checks failure for $failureItem',
      () async {
        final playback = FakePlayback();
        final feed = controller(playback, (_) async => page(['a']));
        await feed.initialize();
        await flush();
        if (failureItem != 'none') {
          playback.progress.value = BrightonFeedProgress(
            itemId: failureItem,
            error: StateError('buffer timeout'),
          );
        }
        final pending = Completer<bool>();
        playback.selecting = (_) => pending.future;
        final retry = feed.select(0, force: true);
        await flush();
        expect(feed.switching, true);
        await feed.setPlaying(false);
        expect(feed.switching, false);
        expect(feed.playbackError, isNull);
        playback.selecting = null;
        await feed.setPlaying(true);
        pending.complete(false);
        await retry;
        await flush();
        expect(playback.selections.length, failureItem == 'a' ? 3 : 2);
        expect(playback.playingIntent, true);
        expect(feed.playbackError, isNull);
        if (failureItem == 'a') expect(playback.progress.value.error, isNull);
        await feed.close();
        feed.dispose();
      },
    );
  }

  test(
    'explicit tail checks reuse the end cursor, deduplicate, and append without resetting playback',
    () async {
      final playback = FakePlayback();
      var checks = 0;
      Completer<BrightonFeedPage<String>>? pending;
      final feed = controller(playback, (request) async {
        if (request.isRefresh) return page(['a'], cursor: 'after-a');
        expect(request.isTailCheck, isTrue);
        expect(request.cursor, 'after-a');
        checks++;
        return pending?.future ?? Future.value(page([]));
      });
      await feed.initialize();
      await flush();
      await feed.loadMore();
      expect(checks, 0);
      await feed.checkTail();
      expect(checks, 1);
      expect(feed.tailChecked, isTrue);
      pending = Completer<BrightonFeedPage<String>>();
      final one = feed.checkTail(), two = feed.checkTail();
      expect(identical(one, two), isTrue);
      expect(feed.checkingTail, isTrue);
      pending.complete(page(['a', 'b'], cursor: 'after-b'));
      await one;
      expect(checks, 2);
      expect(feed.items, ['a', 'b']);
      expect(feed.index, 0);
      expect(playback.active, 'a');
      expect(playback.resets, 1);
      expect(feed.tailChecked, isFalse);
      await feed.close();
      feed.dispose();
    },
  );
  test(
    'refresh cancels a late tail check without appending obsolete items',
    () async {
      final playback = FakePlayback();
      final pending = Completer<BrightonFeedPage<String>>();
      BrightonFeedRequest? old;
      final feed = controller(playback, (r) {
        if (r.isRefresh) return Future.value(page(['a']));
        old = r;
        return pending.future;
      });
      await feed.initialize();
      await flush();
      final check = feed.checkTail();
      await feed.refresh();
      expect(old!.isCancelled, isTrue);
      pending.complete(page(['obsolete']));
      await check;
      expect(feed.items, ['a']);
      expect(feed.tailChecked, isFalse);
      await feed.close();
      feed.dispose();
    },
  );

  test(
    'real playback progress resumes buffer deferrals but never permanent warm failures',
    () async {
      for (final deferred in [true, false]) {
        final playback = FakePlayback()
          ..prepared = false
          ..waitingForBuffer = deferred;
        final feed = controller(playback, (r) async => page(['a', 'b']));
        await feed.initialize();
        await flush();
        await Future<void>.delayed(const Duration(milliseconds: 1300));
        expect(playback.warms.length, 3);
        playback.prepared = true;
        playback.progress.value = const BrightonFeedProgress(
          itemId: 'a',
          position: Duration(seconds: 2),
          duration: Duration(seconds: 60),
          playing: true,
        );
        await Future<void>.delayed(const Duration(milliseconds: 160));
        expect(playback.warms.length, deferred ? 4 : 3);
        await feed.close();
        feed.dispose();
      }
    },
  );
  test(
    'a short first page starts one next-page request without waiting for a swipe',
    () async {
      final playback = FakePlayback();
      final requests = <BrightonFeedRequest>[];
      final feed = controller(playback, (r) async {
        requests.add(r);
        return r.isRefresh
            ? page(['a'], more: true, cursor: 'next')
            : page(['b']);
      });
      await feed.initialize();
      await flush();
      expect(requests.length, 2);
      expect(requests.last.cursor, 'next');
      expect(feed.items, ['a', 'b']);
      expect(feed.index, 0);
      expect(playback.resets, 1);
      await feed.close();
      feed.dispose();
    },
  );
  test(
    'data-only fallback warms once without claiming a decoded neighbour',
    () async {
      final playback = FakePlayback()
        ..decoded = false
        ..prepared = false;
      final feed = controller(playback, (r) async => page(['a', 'b']));
      await feed.initialize();
      await flush();
      await Future<void>.delayed(const Duration(milliseconds: 750));
      expect(playback.warms, ['b']);
      expect(playback.isReady(media('b')), isFalse);
      await feed.close();
      feed.dispose();
    },
  );
  test(
    'initialize and refresh deduplicate even during a reentrant listener',
    () async {
      final playback = FakePlayback(),
          gate = Completer<BrightonFeedPage<String>>();
      var calls = 0;
      final feed = controller(playback, (r) {
        calls++;
        return gate.future;
      });
      feed.addListener(() {
        if (feed.refreshing) unawaited(feed.refresh());
      });
      final one = feed.initialize(), two = feed.initialize();
      expect(identical(one, two), isTrue);
      gate.complete(page(['a', 'a', 'b']));
      await one;
      await flush();
      expect(calls, 1);
      expect(feed.items, ['a', 'b']);
      expect(playback.active, 'a');
      await feed.close();
      feed.dispose();
    },
  );
  test(
    'threshold passes cursor once; append retains selected player; hasMore stops',
    () async {
      final playback = FakePlayback(), requests = <BrightonFeedRequest>[];
      final next = Completer<BrightonFeedPage<String>>();
      final feed = controller(playback, (r) async {
        requests.add(r);
        return r.isRefresh
            ? page(['a', 'b', 'c', 'd'], more: true, cursor: 'cursor-1')
            : next.future;
      });
      await feed.initialize();
      await flush();
      expect(requests.length, 1);
      await feed.select(2);
      final loading = feed.loadMore();
      expect(requests.length, 2);
      expect(requests.last.cursor, 'cursor-1');
      next.complete(page(['d', 'e', 'f']));
      await loading;
      expect(feed.items, ['a', 'b', 'c', 'd', 'e', 'f']);
      expect(feed.index, 2);
      expect(playback.resets, 1);
      expect(playback.active, 'c');
      await feed.loadMore();
      expect(requests.length, 2);
      expect(requests.last.isCancelled, isFalse);
      await feed.close();
      feed.dispose();
    },
  );
  test(
    'refresh aborts a hung page; its late data/error cannot overwrite refreshed list',
    () async {
      for (final lateError in [false, true]) {
        final playback = FakePlayback(),
            hung = Completer<BrightonFeedPage<String>>();
        var refreshes = 0;
        BrightonFeedRequest? old;
        final feed = controller(playback, (r) async {
          if (r.isRefresh) {
            final first = ++refreshes == 1;
            return page([first ? 'a' : 'new'], more: first);
          }
          old = r;
          return hung.future;
        }, loadAhead: 0);
        await feed.initialize();
        await flush();
        final obsolete = feed.loadMore();
        await flush();
        await feed.refresh();
        await obsolete;
        await flush();
        expect(old!.isCancelled, isTrue);
        expect(feed.items, ['new']);
        if (lateError) {
          hung.completeError(StateError('late'));
        } else {
          hung.complete(page(['obsolete']));
        }
        await flush();
        expect(feed.items, ['new']);
        expect(feed.pageError, isNull);
        await feed.close();
        feed.dispose();
      }
    },
  );
  test(
    'page failure requires explicit retry; refresh failure keeps playback and list',
    () async {
      final playback = FakePlayback();
      var failing = false, calls = 0;
      final feed = controller(playback, (r) async {
        calls++;
        if (failing) throw StateError('offline');
        return page(['a', 'b', 'c'], more: true, cursor: 2);
      });
      await feed.initialize();
      await flush();
      failing = true;
      await feed.loadMore();
      expect(feed.pageError, isNotNull);
      await feed.loadMore();
      await feed.loadMore();
      expect(calls, 2);
      await feed.loadMore(retry: true);
      expect(calls, 3);
      await feed.refresh();
      expect(feed.refreshError, isNotNull);
      expect(feed.items, ['a', 'b', 'c']);
      expect(playback.active, 'a');
      expect(playback.resets, 1);
      await feed.close();
      feed.dispose();
    },
  );
  test('empty duplicate page with hasMore is bounded and retryable', () async {
    final playback = FakePlayback();
    var calls = 0;
    final feed = controller(playback, (r) async {
      calls++;
      return page(['a', 'b', 'c'], more: true);
    });
    await feed.initialize();
    await flush();
    await feed.loadMore();
    expect(feed.pageError, isNotNull);
    await feed.loadMore();
    expect(calls, 2);
    await feed.close();
    feed.dispose();
  });
  test(
    'request timeout signals HTTP cancellation and close ends hung refresh',
    () async {
      final playback = FakePlayback();
      BrightonFeedRequest? request;
      final feed = controller(playback, (r) {
        request = r;
        return Completer<BrightonFeedPage<String>>().future;
      }, requestTimeout: const Duration(milliseconds: 20));
      await feed.initialize();
      expect(request!.isCancelled, isTrue);
      expect(feed.refreshError, isA<TimeoutException>());
      final pending = feed.refresh();
      await feed.close();
      await pending;
      expect(request!.isCancelled, isTrue);
      feed.dispose();
    },
  );
  test(
    'latest selection wins over a late result without a page rollback',
    () async {
      final playback = FakePlayback(), old = Completer<bool>();
      final feed = controller(playback, (r) async => page(['a', 'b', 'c']));
      await feed.initialize();
      await flush();
      playback.selecting = (id) => id == 'b' ? old.future : Future.value(true);
      final stale = feed.select(1);
      await feed.select(2);
      old.complete(false);
      await stale;
      expect(feed.index, 2);
      expect(feed.playbackError, isNull);
      expect(playback.active, 'c');
      playback.selecting = (_) => Future.error(StateError('failed'));
      await feed.select(1);
      expect(feed.index, 1);
      expect(feed.playbackError, isNotNull);
      await feed.close();
      feed.dispose();
    },
  );
  test(
    'only transient selected failure retries once; new selection cancels retry',
    () async {
      final playback = FakePlayback();
      final feed = controller(playback, (r) async => page(['a', 'b', 'c']));
      await feed.initialize();
      await flush();
      playback.selecting = (id) {
        if (id == 'b') throw const FeedSupplyFailure();
        return Future.value(true);
      };
      final stale = feed.select(1);
      await flush();
      await feed.select(2);
      await stale;
      expect(playback.selections.where((id) => id == 'b').length, 1);
      expect(feed.index, 2);
      await feed.select(1);
      expect(playback.selections.where((id) => id == 'b').length, 3);
      expect(feed.playbackError, isA<FeedSupplyFailure>());
      await feed.close();
      feed.dispose();
    },
  );
  test(
    'a superseded failing item is not restarted by reverse-neighbour preload',
    () async {
      final playback = FakePlayback();
      final feed = controller(playback, (r) async => page(['a', 'b', 'c']));
      await feed.initialize();
      await flush();
      playback.selecting = (id) {
        if (id == 'b') throw const FeedSupplyFailure();
        return Future.value(true);
      };
      final obsolete = feed.select(1);
      await flush();
      await feed.select(2);
      await obsolete;
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(playback.warms, isNot(contains('b')));
      expect(playback.selections.where((id) => id == 'b').length, 1);
      await feed.close();
      feed.dispose();
    },
  );
  test(
    'pause and lifecycle revoke pending interactions and never auto resume',
    () async {
      final playback = FakePlayback();
      final feed = controller(playback, (r) async => page(['a', 'b']));
      await feed.initialize();
      await flush();
      await feed.setPlaying(false);
      await feed.seek(const Duration(seconds: 20));
      expect(playback.intent, isFalse);
      expect(playback.seeks.length, 1);
      await feed.suspend();
      expect(await feed.seek(Duration.zero), isFalse);
      await feed.select(1);
      expect(feed.index, 0);
      await feed.foreground();
      expect(playback.intent, isFalse);
      await feed.close();
      feed.dispose();
      expect(playback.closes, 1);
    },
  );
}
