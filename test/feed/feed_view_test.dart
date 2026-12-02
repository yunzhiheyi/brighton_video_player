import 'dart:async';
import 'package:brighton_video_player/brighton_feed.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'feed_test_support.dart';

class _ClosingPlayback extends FakePlayback {
  final gate = Completer<void>();
  @override
  Future<void> close() async {
    await gate.future;
    await super.close();
  }
}

class _FailedClosePlayback extends FakePlayback {
  @override
  Future<void> close() async => throw StateError('native release failed');
}

class _DataPlayback extends FakePlayback {
  final started = Completer<void>(), stopped = Completer<void>();
  @override
  Future<bool> prefetchData(
    BrightonFeedMedia media,
    Future<void> cancelled,
  ) async {
    if (!started.isCompleted) started.complete();
    await cancelled;
    if (!stopped.isCompleted) stopped.complete();
    return false;
  }
}

void main() {
  Future<void> mount(
    WidgetTester tester,
    BrightonFeedController<String> feed, {
    VoidCallback? onTap,
    BrightonFeedStrings strings = const BrightonFeedStrings(),
    BrightonFeedErrorBuilder? errorBuilder,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          body: BrightonFeedView<String>(
            controller: feed,
            strings: strings,
            errorBuilder: errorBuilder,
            overlayBuilder: (context, id, index) => Stack(
              children: [
                Positioned(top: 80, left: 20, child: Text('business-$id')),
                Positioned(
                  right: 20,
                  bottom: 120,
                  child: TextButton(
                    onPressed: onTap ?? () {},
                    child: const Text('业务按钮'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
  }

  Future<void> finish(
    WidgetTester tester,
    BrightonFeedController<String> feed,
  ) async {
    await tester.pumpWidget(const SizedBox());
    await feed.close();
    feed.dispose();
    await tester.pump();
  }

  testWidgets('localized empty copy updates without resetting the feed', (
    tester,
  ) async {
    final playback = FakePlayback();
    var loads = 0;
    final feed = controller(playback, (r) async {
      loads++;
      return page([]);
    });
    await mount(
      tester,
      feed,
      strings: const BrightonFeedStrings(empty: 'No videos'),
    );
    expect(find.text('No videos'), findsOneWidget);
    await mount(
      tester,
      feed,
      strings: const BrightonFeedStrings(empty: 'Keine Videos'),
    );
    expect(find.text('No videos'), findsNothing);
    expect(find.text('Keine Videos'), findsOneWidget);
    expect(loads, 1);
    await finish(tester, feed);
  });

  testWidgets(
    'localized buffering and accessibility labels retain the same video',
    (tester) async {
      final playback = FakePlayback();
      final feed = controller(playback, (r) async => page(['a', 'b']));
      await mount(tester, feed);
      final video = find.byKey(const ValueKey('brighton-feed-video-0'));
      final element = video.evaluate().single;
      playback.progress.value = const BrightonFeedProgress(
        itemId: 'a',
        duration: Duration(minutes: 1),
        playing: true,
        buffering: true,
      );
      await mount(
        tester,
        feed,
        strings: const BrightonFeedStrings(
          buffering: 'Buffering',
          loadingLabel: 'Loading video',
        ),
      );
      await tester.pump(const Duration(milliseconds: 1400));
      expect(find.text('Buffering'), findsOneWidget);
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .semanticsLabel,
        'Loading video',
      );
      expect(video.evaluate().single, same(element));
      expect(playback.selections, ['a']);
      await finish(tester, feed);
    },
  );

  for (final kind in [
    BrightonFeedErrorKind.refresh,
    BrightonFeedErrorKind.playback,
    BrightonFeedErrorKind.pagination,
  ]) {
    testWidgets('custom $kind error UI keeps its original retry action', (
      tester,
    ) async {
      final playback = FakePlayback();
      var calls = 0;
      final feed = controller(playback, (r) async {
        calls++;
        if (kind == BrightonFeedErrorKind.refresh && calls == 1) {
          throw StateError('private URL');
        }
        if (kind == BrightonFeedErrorKind.pagination) {
          if (r.isRefresh) return page(['a'], more: true);
          if (calls == 2) throw StateError('private URL');
        }
        return page(['a', 'b']);
      }, loadAhead: 0);
      BrightonFeedErrorKind? received;
      await mount(
        tester,
        feed,
        errorBuilder: (context, errorKind, retry) {
          received = errorKind;
          return TextButton(onPressed: retry, child: const Text('Try again'));
        },
      );
      final video = find.byKey(const ValueKey('brighton-feed-video-0'));
      final element = video.evaluate().firstOrNull;
      if (kind == BrightonFeedErrorKind.playback) {
        playback.progress.value = BrightonFeedProgress(
          itemId: 'a',
          error: StateError('private URL'),
        );
        await tester.pump();
      }
      expect(received, kind);
      expect(find.text('Try again'), findsOneWidget);
      expect(find.textContaining('private URL'), findsNothing);
      if (kind == BrightonFeedErrorKind.playback) {
        expect(video.evaluate().single, same(element));
      }
      await tester.tap(find.text('Try again'));
      await tester.pump();
      await tester.pump();
      expect(find.text('Try again'), findsNothing);
      expect(feed.refreshError, isNull);
      expect(feed.pageError, isNull);
      expect(feed.playbackError, isNull);
      expect(playback.active, 'a');
      await finish(tester, feed);
    });
  }

  testWidgets(
    'custom release failure has no unsafe retry or replacement playback',
    (tester) async {
      final old = controller(
        _FailedClosePlayback(),
        (r) async => page(['old']),
      );
      await mount(tester, old);
      final playback = FakePlayback();
      final next = controller(playback, (r) async => page(['next']));
      BrightonFeedErrorKind? kind;
      VoidCallback? retry;
      await mount(
        tester,
        next,
        errorBuilder: (context, value, action) {
          kind = value;
          retry = action;
          return const Text('Reopen this page');
        },
      );
      await tester.pump();
      expect(kind, BrightonFeedErrorKind.release);
      expect(retry, isNull);
      expect(find.text('Reopen this page'), findsOneWidget);
      expect(playback.selections, isEmpty);
      await finish(tester, next);
      old.dispose();
    },
  );

  testWidgets('cold loading keeps the poster and defers its single hint', (
    tester,
  ) async {
    final gate = Completer<bool>();
    final playback = FakePlayback()..selecting = (_) => gate.future;
    final feed = controller(playback, (r) async => page(['a', 'b']));
    await mount(tester, feed);
    final track = find.byKey(const ValueKey('brighton-feed-loading-track'));
    expect(track, findsOneWidget);
    expect(
      tester
          .widget<AnimatedOpacity>(
            find.ancestor(
              of: find.text('正在准备画面'),
              matching: find.byType(AnimatedOpacity),
            ),
          )
          .opacity,
      0,
    );
    await tester.pump(const Duration(milliseconds: 1250));
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      tester
          .widget<AnimatedOpacity>(
            find.ancestor(
              of: find.text('正在准备画面'),
              matching: find.byType(AnimatedOpacity),
            ),
          )
          .opacity,
      1,
    );
    expect(find.text('正在加载视频'), findsNothing);
    gate.complete(true);
    await tester.pump();
    await tester.pump();
    expect(track, findsNothing);
    expect(find.text('正在准备画面'), findsNothing);
    expect(find.byKey(const ValueKey('brighton-feed-video-0')), findsOneWidget);
    await finish(tester, feed);
  });
  testWidgets('loading never blocks a newer vertical swipe or a business tap', (
    tester,
  ) async {
    final gate = Completer<bool>();
    final playback = FakePlayback()
      ..selecting = (id) => id == 'a' ? gate.future : Future.value(true);
    var taps = 0;
    final feed = controller(playback, (r) async => page(['a', 'b', 'c']));
    await mount(tester, feed, onTap: () => taps++);
    await tester.tap(find.text('业务按钮').first);
    expect(taps, 1);
    await tester.drag(
      find.byKey(const ValueKey('brighton-feed-pages')),
      const Offset(0, -450),
    );
    await tester.pumpAndSettle();
    expect(feed.index, 1);
    expect(playback.active, 'b');
    gate.complete(true);
    await tester.pump();
    expect(playback.active, 'b');
    expect(
      find.byKey(const ValueKey('brighton-feed-loading-track')),
      findsNothing,
    );
    await finish(tester, feed);
  });
  testWidgets(
    'a buffering line retains the mounted video and clears on recovery',
    (tester) async {
      final playback = FakePlayback();
      final feed = controller(playback, (r) async => page(['a', 'b']));
      await mount(tester, feed);
      final video = find.byKey(const ValueKey('brighton-feed-video-0'));
      final element = video.evaluate().single;
      playback.progress.value = const BrightonFeedProgress(
        itemId: 'a',
        duration: Duration(minutes: 1),
        buffering: true,
        playing: true,
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('brighton-feed-loading-track')),
        findsOneWidget,
      );
      expect(video.evaluate().single, same(element));
      final hint = find.ancestor(
        of: find.text('视频缓冲中'),
        matching: find.byType(AnimatedOpacity),
      );
      expect(tester.widget<AnimatedOpacity>(hint).opacity, 0);
      await tester.pump(const Duration(milliseconds: 1250));
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.widget<AnimatedOpacity>(hint).opacity, 1);
      await feed.setPlaying(false);
      await tester.pump();
      expect(find.text('视频缓冲中'), findsNothing);
      expect(
        find.byKey(const ValueKey('brighton-feed-loading-track')),
        findsNothing,
      );
      await feed.setPlaying(true);
      playback.progress.value = const BrightonFeedProgress(
        itemId: 'a',
        duration: Duration(minutes: 1),
        playing: true,
      );
      await tester.pump();
      expect(
        find.byKey(const ValueKey('brighton-feed-loading-track')),
        findsNothing,
      );
      expect(video.evaluate().single, same(element));
      expect(find.text('视频缓冲中'), findsNothing);
      await finish(tester, feed);
    },
  );

  testWidgets(
    'an active playback failure offers retry without replacing the video early',
    (tester) async {
      final playback = FakePlayback();
      final feed = controller(playback, (r) async => page(['a', 'b']));
      await mount(tester, feed);
      final video = find.byKey(const ValueKey('brighton-feed-video-0'));
      final element = video.evaluate().single;
      playback.progress.value = BrightonFeedProgress(
        itemId: 'a',
        error: StateError('buffer timeout'),
      );
      await tester.pump();
      expect(find.text('播放失败，点击重试'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('brighton-feed-loading-track')),
        findsNothing,
      );
      expect(video.evaluate().single, same(element));
      await tester.tap(find.text('播放失败，点击重试'));
      await tester.pump();
      await tester.pump();
      expect(feed.playbackError, isNull);
      expect(find.text('播放失败，点击重试'), findsNothing);
      await finish(tester, feed);
    },
  );

  testWidgets(
    'one tail gesture checks the API once; downward reversal leaves the tail immediately',
    (tester) async {
      final playback = FakePlayback();
      var checks = 0;
      final feed = controller(playback, (r) async {
        if (r.isRefresh) return page(['a', 'b'], cursor: 'end');
        expect(r.isTailCheck, isTrue);
        checks++;
        return page([]);
      });
      await mount(tester, feed);
      final pages = find.byKey(const ValueKey('brighton-feed-pages'));
      await tester.drag(pages, const Offset(0, -450));
      await tester.pumpAndSettle();
      expect(feed.index, 1);
      expect(checks, 0);
      final gesture = await tester.startGesture(tester.getCenter(pages));
      for (var i = 0; i < 5; i++) {
        await gesture.moveBy(const Offset(0, -100));
        await tester.pump();
      }
      expect(checks, 1);
      await gesture.up();
      await tester.pump();
      expect(find.text('暂时没有更多视频'), findsOneWidget);
      // Start reversal immediately, without waiting for a tail bounce to settle.
      await tester.drag(pages, const Offset(0, 450));
      await tester.pumpAndSettle();
      expect(feed.index, 0);
      expect(playback.active, 'a');
      expect(checks, 1);
      await finish(tester, feed);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );
  testWidgets(
    'fractional viewport height tail check triggers on the seventh page',
    (tester) async {
      tester.view.physicalSize = const Size(1080, 2408);
      tester.view.devicePixelRatio = 2.625;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final playback = FakePlayback();
      var checks = 0;
      final feed = controller(playback, (r) async {
        if (r.isRefresh) {
          return page([
            'v0',
            'v1',
            'v2',
            'v3',
            'v4',
            'v5',
            'v6',
          ], cursor: 'end');
        }
        expect(r.isTailCheck, isTrue);
        checks++;
        return page([]);
      });
      await mount(tester, feed);
      final pages = find.byKey(const ValueKey('brighton-feed-pages'));
      final h = tester.getSize(pages).height;
      for (var i = 0; i < 6; i++) {
        await tester.drag(pages, Offset(0, -h * 0.6));
        await tester.pumpAndSettle();
      }
      expect(feed.index, 6);
      expect(checks, 0);
      final gesture = await tester.startGesture(tester.getCenter(pages));
      await gesture.moveBy(Offset(0, -h * 0.25));
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.moveBy(Offset(0, -h * 0.55));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(checks, 1);
      expect(feed.tailChecked, isTrue);
      expect(find.text('暂时没有更多视频'), findsOneWidget);
      await finish(tester, feed);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );
  testWidgets(
    'continuous swipe from penultimate page does not trigger tail check',
    (tester) async {
      final playback = FakePlayback();
      var checks = 0;
      final feed = controller(playback, (r) async {
        if (r.isRefresh) return page(['a', 'b'], cursor: 'end');
        checks++;
        return page([]);
      });
      await mount(tester, feed);
      final pages = find.byKey(const ValueKey('brighton-feed-pages'));
      final h = tester.getSize(pages).height;
      final gesture = await tester.startGesture(
        tester.getRect(pages).bottomCenter - const Offset(0, 20),
      );
      await gesture.moveBy(Offset(0, -h * 0.65));
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.moveBy(Offset(0, -h * 0.65));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(feed.index, 1);
      expect(checks, 0);
      await finish(tester, feed);
    },
  );
  testWidgets(
    'tail pull started while the last page is still settling still checks the API once',
    (tester) async {
      final playback = FakePlayback();
      var checks = 0;
      final feed = controller(playback, (r) async {
        if (r.isRefresh) return page(['a', 'b'], cursor: 'end');
        expect(r.isTailCheck, isTrue);
        checks++;
        return page([]);
      });
      await mount(tester, feed);
      final pages = find.byKey(const ValueKey('brighton-feed-pages'));
      final h = tester.getSize(pages).height;
      final enterLast = await tester.startGesture(tester.getCenter(pages));
      await enterLast.moveBy(Offset(0, -h * 0.78));
      await tester.pump();
      await enterLast.up();
      await tester.pump(const Duration(milliseconds: 16));
      final pageController = tester.widget<PageView>(pages).controller!;
      expect(feed.index, 1);
      expect(checks, 0);
      expect(pageController.position.extentAfter, greaterThan(0));
      expect(pageController.position.extentAfter, lessThanOrEqualTo(h * 0.25));
      final gesture = await tester.startGesture(tester.getCenter(pages));
      await gesture.moveBy(Offset(0, -h * 0.25));
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.moveBy(Offset(0, -h * 0.55));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(checks, 1);
      expect(feed.tailChecked, isTrue);
      await finish(tester, feed);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );
  for (final action in ['pause', 'seek', 'suspend']) {
    testWidgets(
      '$action stops distant byte I/O without replacing the selected item',
      (tester) async {
        final playback = _DataPlayback();
        final feed = controller(
          playback,
          (r) async => page(['a', 'b', 'c', 'd', 'e']),
        );
        await mount(tester, feed);
        await tester.pump(const Duration(milliseconds: 150));
        await tester.pump();
        await tester.pump();
        expect(playback.started.isCompleted, true);
        if (action == 'pause') await feed.setPlaying(false);
        if (action == 'seek') await feed.seek(const Duration(seconds: 5));
        if (action == 'suspend') await feed.suspend();
        await tester.pump();
        expect(playback.stopped.isCompleted, true);
        expect(feed.index, 0);
        expect(playback.active, 'a');
        await finish(tester, feed);
      },
    );
  }
  testWidgets('an old seek completion cannot clear the next drag preview', (
    tester,
  ) async {
    final playback = FakePlayback()..seekGate = Completer<bool>();
    final feed = controller(playback, (r) async => page(['a', 'b']));
    await mount(tester, feed);
    final bar = find.byKey(const ValueKey('brighton-feed-progress'));
    final one = await tester.startGesture(tester.getCenter(bar));
    await one.moveBy(const Offset(50, 0));
    await tester.pump();
    await one.moveBy(const Offset(50, 0));
    await one.up();
    await tester.pump();
    expect(playback.seeks.length, 1);
    final two = await tester.startGesture(tester.getCenter(bar));
    await two.moveBy(const Offset(60, 0));
    await tester.pump();
    await two.moveBy(const Offset(60, 0));
    await tester.pump();
    playback.seekGate!.complete(true);
    await tester.pump();
    expect(find.textContaining(' / 01:00'), findsOneWidget);
    await two.up();
    await tester.pumpAndSettle();
    expect(playback.seeks.length, 2);
    await finish(tester, feed);
  });
  testWidgets(
    'controller replacement waits for the old native route to close',
    (tester) async {
      final oldPlayback = _ClosingPlayback(), nextPlayback = FakePlayback();
      var nextRequests = 0;
      final old = controller(oldPlayback, (r) async => page(['a']));
      final next = controller(nextPlayback, (r) async {
        nextRequests++;
        return page(['b']);
      });
      await mount(tester, old);
      await mount(tester, next);
      expect(nextRequests, 0);
      oldPlayback.gate.complete();
      await tester.pumpAndSettle();
      expect(nextRequests, 1);
      expect(oldPlayback.closed, isTrue);
      await finish(tester, next);
      old.dispose();
    },
  );
  testWidgets(
    'vertical paging works through business overlay; its buttons still receive taps',
    (tester) async {
      final playback = FakePlayback();
      var taps = 0;
      final feed = controller(playback, (r) async => page(['a', 'b', 'c']));
      await mount(tester, feed, onTap: () => taps++);
      await tester.tap(find.text('业务按钮').first);
      expect(taps, 1);
      expect(feed.index, 0);
      final pages = find.byKey(const ValueKey('brighton-feed-pages'));
      await tester.drag(pages, const Offset(0, -450));
      await tester.pumpAndSettle();
      expect(feed.index, 1);
      expect(playback.active, 'b');
      expect(find.text('business-b'), findsOneWidget);
      await finish(tester, feed);
    },
  );
  testWidgets(
    'horizontal scrub previews without native seeks, releases once and retains pause',
    (tester) async {
      final playback = FakePlayback();
      final feed = controller(playback, (r) async => page(['a', 'b', 'c']));
      await mount(tester, feed);
      await feed.setPlaying(false);
      await tester.pump();
      final slider = find.byKey(const ValueKey('brighton-feed-progress'));
      final box = tester.getRect(slider);
      final gesture = await tester.startGesture(
        Offset(box.left + 25, box.center.dy),
      );
      await gesture.moveBy(const Offset(180, 0));
      await tester.pump();
      await gesture.moveBy(const Offset(100, 0));
      await tester.pump();
      expect(playback.seeks, isEmpty);
      expect(feed.index, 0);
      expect(find.textContaining(' / 01:00'), findsOneWidget);
      await gesture.up();
      await tester.pump();
      await tester.pump();
      expect(playback.seeks.length, 1);
      expect(playback.seeks.single, greaterThan(Duration.zero));
      expect(playback.intent, isFalse);
      expect(feed.index, 0);
      await finish(tester, feed);
    },
  );
  testWidgets(
    'vertical drag starting on progress bar still changes the page; tap does not seek',
    (tester) async {
      final playback = FakePlayback();
      final feed = controller(playback, (r) async => page(['a', 'b', 'c']));
      await mount(tester, feed);
      final slider = find.byKey(const ValueKey('brighton-feed-progress'));
      await tester.tap(slider);
      await tester.pump();
      expect(playback.seeks, isEmpty);
      await tester.dragFrom(tester.getCenter(slider), const Offset(0, -450));
      await tester.pumpAndSettle();
      expect(feed.index, 1);
      expect(playback.seeks, isEmpty);
      await finish(tester, feed);
    },
  );
  testWidgets(
    'holding the progress bar before a vertical drag does not lock paging',
    (tester) async {
      final playback = FakePlayback();
      final feed = controller(playback, (r) async => page(['a', 'b']));
      await mount(tester, feed);
      final bar = find.byKey(const ValueKey('brighton-feed-progress'));
      final gesture = await tester.startGesture(tester.getCenter(bar));
      await tester.pump(const Duration(milliseconds: 300));
      await gesture.moveBy(const Offset(0, -40));
      await tester.pump();
      await gesture.moveBy(const Offset(0, -410));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(feed.index, 1);
      expect(playback.seeks, isEmpty);
      await finish(tester, feed);
    },
  );
  testWidgets(
    'refresh during scrub cancels stale seek and releases vertical paging',
    (tester) async {
      final playback = FakePlayback();
      final feed = controller(playback, (r) async => page(['a', 'b', 'c']));
      await mount(tester, feed);
      final slider = find.byKey(const ValueKey('brighton-feed-progress'));
      final gesture = await tester.startGesture(tester.getCenter(slider));
      await gesture.moveBy(const Offset(90, 0));
      await tester.pump();
      await feed.refresh();
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(playback.seeks, isEmpty);
      await tester.drag(
        find.byKey(const ValueKey('brighton-feed-pages')),
        const Offset(0, -450),
      );
      await tester.pumpAndSettle();
      expect(feed.index, 1);
      await finish(tester, feed);
    },
  );
  testWidgets(
    'first page pull refreshes via callback; last-page threshold appends without a footer page',
    (tester) async {
      final playback = FakePlayback();
      var refreshes = 0, pages = 0;
      final feed = controller(playback, (r) async {
        if (r.isRefresh) {
          refreshes++;
          return page(['a', 'b', 'c'], more: true, cursor: 'next');
        }
        pages++;
        expect(r.cursor, 'next');
        return page(['d', 'e']);
      }, loadAhead: 0);
      await mount(tester, feed);
      final pager = find.byKey(const ValueKey('brighton-feed-pages'));
      await tester.drag(pager, const Offset(0, 500));
      await tester.pumpAndSettle();
      expect(refreshes, 2);
      await tester.drag(pager, const Offset(0, -450));
      await tester.pumpAndSettle();
      expect(feed.index, 1);
      expect(pages, 0);
      await tester.drag(pager, const Offset(0, -450));
      await tester.pumpAndSettle();
      expect(feed.index, 2);
      expect(pages, 1);
      expect(feed.items.length, 5);
      await tester.drag(pager, const Offset(0, -450));
      await tester.pumpAndSettle();
      expect(feed.index, 3);
      expect(pages, 1);
      await finish(tester, feed);
    },
  );
  testWidgets(
    'returning to the first page never reuses an old refresh gesture',
    (tester) async {
      final playback = FakePlayback();
      var refreshes = 0;
      final feed = controller(playback, (r) async {
        refreshes++;
        return page(['a', 'b', 'c']);
      });
      await mount(tester, feed);
      final pager = find.byKey(const ValueKey('brighton-feed-pages'));
      for (final delta in [-450.0, -450.0, 450.0, 450.0]) {
        await tester.drag(pager, Offset(0, delta));
        await tester.pumpAndSettle();
      }
      expect(feed.index, 0);
      expect(refreshes, 1);
      await tester.drag(pager, const Offset(0, 500));
      await tester.pumpAndSettle();
      expect(refreshes, 2);
      await finish(tester, feed);
    },
  );
  testWidgets(
    'page errors expose explicit retry while existing playback remains usable',
    (tester) async {
      final playback = FakePlayback();
      var attempts = 0;
      final feed = controller(playback, (r) async {
        if (r.isRefresh) return page(['a', 'b'], more: true);
        if (++attempts == 1) throw StateError('offline');
        return page(['c']);
      }, loadAhead: 0);
      await mount(tester, feed);
      await tester.drag(
        find.byKey(const ValueKey('brighton-feed-pages')),
        const Offset(0, -450),
      );
      await tester.pumpAndSettle();
      expect(find.text('下一页加载失败，点击重试'), findsOneWidget);
      expect(playback.active, 'b');
      await tester.tap(find.text('下一页加载失败，点击重试'));
      await tester.pumpAndSettle();
      expect(attempts, 2);
      expect(feed.items, ['a', 'b', 'c']);
      expect(feed.index, 1);
      await finish(tester, feed);
    },
  );
  testWidgets(
    'empty list can retry refresh and route disposal closes playback',
    (tester) async {
      final playback = FakePlayback();
      var calls = 0;
      final feed = controller(playback, (r) async {
        if (++calls == 1) throw StateError('offline');
        return page(['a']);
      });
      await mount(tester, feed);
      expect(find.text('加载失败，点击重试'), findsOneWidget);
      await tester.tap(find.text('加载失败，点击重试'));
      await tester.pumpAndSettle();
      expect(playback.active, 'a');
      await finish(tester, feed);
      expect(playback.closes, 1);
    },
  );
}
