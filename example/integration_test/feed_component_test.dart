import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:brighton_native_android/feed_playback.dart';
import 'package:brighton_native_avfoundation/feed_playback.dart';
import 'package:brighton_video_player/brighton_feed.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'public Feed portrait refresh, API paging, Flutter overlay and paused scrub',
    (tester) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      final samples = decodeVideoSamples(
        const String.fromEnvironment('VIDEO_SAMPLES'),
      );
      expect(samples.length, greaterThanOrEqualTo(5));
      final BrightonFeedPlayback playback = Platform.isIOS
          ? BrightonIOSFeedPlayback()
          : BrightonAndroidFeedPlayback();
      Future<void> snapshot() async {
        if (playback is BrightonIOSFeedPlayback) {
          await playback.snapshot();
        }
        if (playback is BrightonAndroidFeedPlayback) {
          await playback.snapshot();
        }
      }

      var refreshes = 0, pages = 0, taps = 0;
      late BrightonFeedController<VideoSample> feed;
      final metadata = <Map<String, Object?>>[];
      feed = BrightonFeedController<VideoSample>(
        playback: playback,
        loadAhead: 0,
        itemId: (s) => s.id,
        mediaBuilder: (s) => BrightonFeedMedia(
          source: s.toDemoSource(),
          contentLength: s.contentLength!,
        ),
        loadPage: (request) async {
          metadata.add({
            'refresh': request.isRefresh,
            'cursor': request.cursor,
          });
          if (request.isRefresh) {
            refreshes++;
            return BrightonFeedPage(
              items: samples.take(2).toList(),
              hasMore: true,
              nextCursor: 'page-2',
            );
          }
          pages++;
          expect(request.cursor, 'page-2');
          return BrightonFeedPage(
            items: samples.skip(2).take(3).toList(),
            hasMore: false,
          );
        },
      );
      Future<void> tick([int ms = 35]) async {
        await tester.pump(Duration(milliseconds: ms));
        await Future<void>.delayed(Duration(milliseconds: ms));
      }

      Future<void> until(bool Function() ready, {int seconds = 25}) async {
        final clock = Stopwatch()..start();
        while (!ready() && clock.elapsed < Duration(seconds: seconds)) {
          await tick();
        }
        expect(ready(), isTrue);
      }

      VideoPlayerController player() =>
          (tester.widget<VideoPlayer>(find.byType(VideoPlayer))).controller;
      final report = <String, Object?>{
        'schema': 1,
        'scenario': 'public_feed_component',
        'platform': Platform.operatingSystem,
        'physicalDeviceAcceptance': false,
        'passed': false,
      };
      try {
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(),
            home: Scaffold(
              body: BrightonFeedView<VideoSample>(
                controller: feed,
                overlayBuilder: (context, item, index) => Stack(
                  children: [
                    Positioned(
                      left: 16,
                      top: 72,
                      child: Text('${index + 1} · ${item.title}'),
                    ),
                    Positioned(
                      right: 20,
                      bottom: 120,
                      child: TextButton(
                        onPressed: () {
                          taps++;
                        },
                        child: const Text('业务信息按钮'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await until(
          () =>
              !feed.switching &&
              playback.activeItemId == samples.first.id &&
              find.byType(VideoPlayer).evaluate().length == 1,
        );
        await tester.tap(find.text('业务信息按钮').first);
        await tick();
        expect(taps, 1);
        expect(feed.index, 0);
        final pager = find.byKey(const ValueKey('brighton-feed-pages'));
        await tester.drag(pager, Offset(0, -tester.getSize(pager).height * .8));
        await tick();
        await until(
          () =>
              feed.index == 1 &&
              !feed.switching &&
              playback.activeItemId == samples[1].id,
        );
        expect(pages, 1);
        expect(feed.items.length, 5);
        expect(refreshes, 1);
        final afterPagingPlayer = player();
        expect(playback.progress.value.itemId, samples[1].id);
        expect(
          playback.progress.value.duration,
          afterPagingPlayer.value.duration,
        );
        await feed.loadMore();
        expect(pages, 1);
        expect(identical(afterPagingPlayer, player()), isTrue);
        await feed.setPlaying(false);
        await tick();
        final current = player();
        final before = (await current.position)!.inMilliseconds;
        final duration = current.value.duration.inMilliseconds;
        expect(duration, greaterThan(1000));
        final slider = find.byKey(const ValueKey('brighton-feed-progress'));
        final rect = tester.getRect(slider);
        final gesture = await tester.startGesture(
          Offset(rect.left + 24, rect.center.dy),
        );
        await gesture.moveBy(Offset(rect.width * .35, 0));
        await tick();
        await gesture.moveBy(Offset(rect.width * .15, 0));
        await tick();
        final pendingPosition = (await current.position)!.inMilliseconds;
        expect((pendingPosition - before).abs(), lessThan(250));
        expect(feed.index, 1);
        await gesture.up();
        await tick();
        await until(
          () =>
              !feed.switching &&
              (playback.progress.value.position.inMilliseconds -
                          pendingPosition)
                      .abs() >
                  500,
          seconds: 8,
        );
        final after = (await current.position)!.inMilliseconds;
        final seeks = (feed.diagnostics['events'] as List)
            .whereType<Map>()
            .where((row) => row['type'] == 'seek')
            .toList();
        expect(seeks.length, 1);
        expect(playback.playingIntent, isFalse);
        await tick(500);
        final held = (await current.position)!.inMilliseconds;
        expect((held - after).abs(), lessThan(150));
        await snapshot();
        report['pausedSeek'] = {
          'beforeMs': before,
          'previewNativeMs': pendingPosition,
          'afterMs': after,
          'heldMs': held,
          'seekCount': seeks.length,
          'native': feed.diagnostics['native'],
        };
        // A vertical drag originating over the scrubber must still belong to Feed.
        await tester.dragFrom(
          tester.getCenter(slider),
          Offset(0, -tester.getSize(pager).height * .8),
        );
        await tick();
        await until(
          () =>
              feed.index == 2 &&
              !feed.switching &&
              playback.activeItemId == samples[2].id,
        );
        expect(playback.playingIntent, isFalse);
        await feed.setPlaying(true);
        await tick();
        final resumed = player();
        expect(await feed.seek(const Duration(seconds: 1)), isTrue);
        final start = (await resumed.position)!.inMilliseconds;
        await until(
          () => playback.progress.value.position.inMilliseconds >= start + 500,
          seconds: 6,
        );
        report['playingSeekAdvanced'] = true;
        for (var i = 0; i < 2; i++) {
          await tester.drag(
            pager,
            Offset(0, tester.getSize(pager).height * .8),
          );
          await tick();
          await until(() => feed.index == 1 - i && !feed.switching);
        }
        final pagesController = tester.widget<PageView>(pager).controller!;
        await until(
          () => !pagesController.position.isScrollingNotifier.value,
          seconds: 3,
        );
        final refreshBefore = refreshes;
        report['beforePull'] = {'refreshes': refreshes, 'index': feed.index};
        expect(refreshes, 1);
        await tester.timedDragFrom(
          tester.getTopLeft(pager) + const Offset(100, 100),
          Offset(0, math.min(600, tester.getSize(pager).height - 130)),
          const Duration(milliseconds: 500),
        );
        await tick();
        await until(
          () =>
              refreshes == refreshBefore + 1 &&
              !feed.refreshing &&
              !feed.switching &&
              playback.activeItemId == samples.first.id,
        );
        expect(feed.index, 0);
        expect(feed.items.length, 2);
        await snapshot();
        final native = feed.diagnostics['native'] as Map;
        expect((native['players'] as List).length, lessThanOrEqualTo(3));
        expect(
          tester.view.physicalSize.height,
          greaterThan(tester.view.physicalSize.width),
        );
        report.addAll({
          'passed': true,
          'portrait': true,
          'overlayTaps': taps,
          'pageCalls': pages,
          'refreshCalls': refreshes,
          'metadataRequests': metadata,
          'finalNative': native,
          'finalData': feed.diagnostics['feedData'],
        });
      } catch (error) {
        report['failureType'] = error.runtimeType.toString();
        report['failureData'] = feed.diagnostics['feedData'];
        report['failureActiveItemId'] = playback.activeItemId;
        report['expectedFirstId'] = samples.first.id;
        report['metadataRequests'] = metadata;
        report['failurePlayback'] = feed.playbackError?.toString();
        try {
          await snapshot();
          report['failureNative'] = feed.diagnostics['native'];
        } catch (_) {}
        rethrow;
      } finally {
        await feed.close();
        await tester.pumpWidget(const SizedBox());
        feed.dispose();
        report['closed'] = true;
        debugPrintSynchronously(
          'BRIGHTON_COMPONENT_JSON=${jsonEncode(report)}',
        );
      }
    },
  );
}
