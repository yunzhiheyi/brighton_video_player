import 'dart:async';

import 'package:brighton_video_player/brighton_feed.dart';
import 'package:brighton_video_player_example/native_feed_demo_page.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

VideoSample _sample(int i) => VideoSample(
  id: '$i',
  title: 'Video $i',
  url: 'https://example.com/$i.mp4',
  contentLength: 100000,
  etag: '"v1"',
);

class _Playback extends BrightonFeedPlayback {
  String? active;
  bool intent = true, released = false;
  int closes = 0, suspends = 0, resets = 0;
  final Completer<void>? releaseGate;
  _Playback({this.releaseGate});
  @override
  String? get activeItemId => active;
  @override
  String? get displayedItemId => active;
  @override
  bool get playingIntent => intent;
  @override
  Future<void> open() async {}
  @override
  Future<void> reset() async {
    resets++;
    active = null;
  }

  @override
  Future<bool> select(String itemId, BrightonFeedMedia media) async {
    active = itemId;
    progress.value = BrightonFeedProgress(
      itemId: itemId,
      duration: const Duration(seconds: 30),
      playing: intent,
    );
    notifyListeners();
    return true;
  }

  @override
  Future<void> warm(BrightonFeedMedia media) async {}
  @override
  bool isReady(BrightonFeedMedia media) => true;
  @override
  Widget buildVideo(BuildContext context) =>
      const ColoredBox(color: Color(0xff203040));
  @override
  Future<void> setPlaying(bool playing) async {
    intent = playing;
    notifyListeners();
  }

  @override
  Future<bool> seek(Duration position) async => true;
  @override
  Future<void> suspend() async {
    suspends++;
    intent = false;
    notifyListeners();
  }

  @override
  Future<void> foreground() async {}
  @override
  Map<String, Object?> get diagnostics => {};
  @override
  Future<void> close() async {
    closes++;
    await releaseGate?.future;
    released = true;
  }

  @override
  void dispose() {
    progress.dispose();
    super.dispose();
  }
}

Future<void> _open(
  WidgetTester t,
  _Playback playback, {
  required RouteObserver<PageRoute<dynamic>> observer,
  bool attachObserver = true,
  BrightonFeedLoader<VideoSample>? loadPage,
}) async {
  await t.pumpWidget(
    MaterialApp(
      navigatorObservers: attachObserver ? [observer] : [],
      home: Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            key: const ValueKey('host-open'),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<bool>(
                builder: (_) => NativeFeedDemoPage(
                  samples: [for (var i = 1; i <= 7; i++) _sample(i)],
                  playback: playback,
                  snapshot: () async {},
                  disableL3: () async {},
                  routeObserver: observer,
                  loadPage: loadPage,
                ),
              ),
            ),
            child: const Text('Open videos'),
          ),
        ),
      ),
    ),
  );
  await t.tap(find.byKey(const ValueKey('host-open')));
  await t.pumpAndSettle();
}

Future<void> _drag(WidgetTester t, int direction) async {
  final pager = find.byKey(const ValueKey('brighton-feed-pages'));
  await t.drag(pager, Offset(0, -direction * t.getSize(pager).height * .8));
  await t.pumpAndSettle();
}

void main() {
  for (final attached in [false, true]) {
    testWidgets(
      'host Navigator coverage pauses only with its registered observer: $attached',
      (t) async {
        final p = _Playback(), observer = RouteObserver<PageRoute<dynamic>>();
        await _open(t, p, observer: observer, attachObserver: attached);
        expect(p.intent, true);
        final nav = t.state<NavigatorState>(find.byType(Navigator));
        unawaited(
          nav.push(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('Details')),
            ),
          ),
        );
        await t.pumpAndSettle();
        expect(p.intent, !attached);
        nav.pop();
        await t.pumpAndSettle();
        expect(p.intent, !attached);
        if (attached) {
          await t.tap(find.byKey(const ValueKey('native-feed-play-toggle')));
          await t.pumpAndSettle();
          expect(p.intent, true);
        }
        await t.tap(find.byIcon(Icons.arrow_back));
        await t.pumpAndSettle();
        expect(find.byKey(const ValueKey('host-open')), findsOneWidget);
        expect(p.released, true);
        expect(p.closes, 1);
      },
    );
  }

  testWidgets(
    'host back waits for release acknowledgement and repeated back cannot reopen the route',
    (t) async {
      final gate = Completer<void>();
      final p = _Playback(releaseGate: gate);
      await _open(t, p, observer: RouteObserver<PageRoute<dynamic>>());
      await t.tap(find.byIcon(Icons.arrow_back));
      await t.pump();
      expect(p.intent, false);
      expect(p.released, false);
      expect(find.byType(NativeFeedDemoPage), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pump();
      expect(p.closes, 1);
      gate.complete();
      await t.pumpAndSettle();
      expect(p.released, true);
      expect(find.byKey(const ValueKey('host-open')), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'failed release stays on the closed Feed instead of reporting a completed exit',
    (t) async {
      final gate = Completer<void>();
      final p = _Playback(releaseGate: gate);
      await _open(t, p, observer: RouteObserver<PageRoute<dynamic>>());
      expect(p.intent, true);
      await t.tap(find.byIcon(Icons.arrow_back));
      await t.pump();
      gate.completeError(StateError('release failed'));
      await t.pumpAndSettle();
      expect(p.intent, false);
      expect(p.released, false);
      expect(find.byKey(const ValueKey('host-open')), findsNothing);
      expect(find.textContaining('退出失败'), findsWidgets);
      await t.pumpWidget(const SizedBox());
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'external loader appends pagination and tail data without resetting the selected video',
    (t) async {
      final p = _Playback();
      var refreshes = 0, tails = 0, pages = 0;
      await _open(
        t,
        p,
        observer: RouteObserver<PageRoute<dynamic>>(),
        loadPage: (request) async {
          if (request.isRefresh) {
            refreshes++;
            return BrightonFeedPage(
              items: [for (var i = 1; i <= 5; i++) _sample(i)],
              hasMore: true,
              nextCursor: 5,
            );
          }
          if (request.isTailCheck) {
            tails++;
            return BrightonFeedPage(
              items: tails == 1 ? <VideoSample>[] : [_sample(8)],
              hasMore: false,
              nextCursor: tails == 1 ? 7 : 8,
            );
          }
          pages++;
          return BrightonFeedPage(
            items: [_sample(6), _sample(7)],
            hasMore: false,
            nextCursor: 7,
          );
        },
      );
      await _drag(t, 1);
      await _drag(t, 1);
      expect(p.active, '3');
      expect(pages, 1);
      for (var i = 0; i < 4; i++) {
        await _drag(t, 1);
      }
      expect(p.active, '7');
      await _drag(t, 1);
      expect(tails, 1);
      expect(p.active, '7');
      await _drag(t, 1);
      expect(tails, 2);
      expect(p.active, '7');
      await _drag(t, 1);
      expect(p.active, '8');
      expect(find.text('8 / 8'), findsOneWidget);
      expect(refreshes, 1);
      expect(p.resets, 1);
      await t.tap(find.byIcon(Icons.arrow_back));
      await t.pumpAndSettle();
      expect(p.released, true);
    },
  );
}
