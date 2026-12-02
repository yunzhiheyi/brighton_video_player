import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:brighton_native_android/feed_playback.dart';
import 'package:brighton_native_android/frame_source.dart';
import 'package:brighton_native_avfoundation/feed_playback.dart';
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:video_player/video_player.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'fifteen videos reach the tail, overscroll, then all replay in reverse',
    (tester) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      final samples = decodeVideoSamples(
        const String.fromEnvironment('VIDEO_SAMPLES'),
      );
      const real = bool.fromEnvironment('REAL_TAIL_SOURCES');
      if (real) expect(samples.length, greaterThanOrEqualTo(15));
      final sample = samples.first;
      final BrightonFeedPlayback playback = Platform.isIOS
          ? BrightonIOSFeedPlayback()
          : BrightonAndroidFeedPlayback();
      final run = DateTime.now().microsecondsSinceEpoch;
      const cacheCase = String.fromEnvironment('TAIL_CACHE_CASE');
      final metadata = <Map<String, Object?>>[];
      final feed = BrightonFeedController<int>(
        playback: playback,
        itemId: (i) => 'item-$i',
        mediaBuilder: (i) => BrightonFeedMedia(
          source: MediaSource(
            key: ResourceKey(
              tenant: 'tail-regression',
              permissionScope: 'test',
              contentId: '${cacheCase.isEmpty ? run : cacheCase}-$i',
              assetVersion: 'v1',
            ),
            uri: Uri.parse(real ? samples[i].url : sample.url),
            expectedETag: real ? samples[i].etag : sample.etag,
          ),
          contentLength: real
              ? samples[i].contentLength!
              : sample.contentLength!,
        ),
        loadPage: (request) async {
          metadata.add({
            'refresh': request.isRefresh,
            'cursor': request.cursor,
            'tailCheck': request.isTailCheck,
          });
          return BrightonFeedPage(
            items: request.isRefresh ? List.generate(15, (i) => i) : <int>[],
            hasMore: false,
            nextCursor: 'after-15',
          );
        },
      );
      final rows = <Map<String, Object?>>[];
      final report = <String, Object?>{
        'scenario': 'tail_and_full_reverse',
        'platform': Platform.operatingSystem,
        'passed': false,
        'realHousebell': real,
        'cacheCase': cacheCase,
        'pid': pid,
        'rows': rows,
        'requests': metadata,
      };
      Future<void> tick([int ms = 30]) async {
        await tester.pump(Duration(milliseconds: ms));
        await Future<void>.delayed(Duration(milliseconds: ms));
      }

      Future<void> until(bool Function() ready) async {
        final watch = Stopwatch()..start();
        while (!ready() && watch.elapsedMilliseconds < 25000) {
          await tick();
        }
        expect(ready(), isTrue);
      }

      Future<void> check(int i) async {
        final watch = Stopwatch()..start();
        await until(
          () =>
              feed.index == i &&
              !feed.switching &&
              playback.activeItemId == 'item-$i' &&
              playback.displayedItemId == 'item-$i',
        );
        expect(feed.playbackError, isNull);
        final readyMs = watch.elapsedMilliseconds;
        await until(() => playback.progress.value.itemId == 'item-$i');
        final start = playback.progress.value.position;
        final progressWatch = Stopwatch()..start();
        await until(
          () =>
              playback.progress.value.position - start >=
              const Duration(milliseconds: 500),
        );
        if (playback is BrightonIOSFeedPlayback) {
          await playback.snapshot(
            includeRanges: const bool.fromEnvironment('COLLECT_COLD_RANGES'),
          );
        }
        if (playback is BrightonAndroidFeedPlayback) {
          await playback.snapshot();
        }
        final state = playback.diagnostics['native'] as Map;
        expect((state['players'] as List).length, lessThanOrEqualTo(3));
        expect(state['playingIntent'], true);
        expect(state['audioOwnerPlayerId'], state['activePlayerId']);
        final video = tester
            .widget<VideoPlayer>(find.byType(VideoPlayer))
            .controller;
        final source = feed.mediaBuilder(i).source;
        final target =
            ((await video.position)!.inMilliseconds + 250) %
            video.value.duration.inMilliseconds;
        final request = BrightonFrameRequest(
          ticket: 17000 + rows.length,
          resourceDigest: source.key.digest,
          sessionId: 17,
          generation: 1,
          operationId: rows.length + 1,
          surfaceGeneration: 1,
          target: Duration(milliseconds: target),
        );
        final BrightonFrameSource output = Platform.isIOS
            ? BrightonAVFrameSource()
            : BrightonAndroidFrameSource();
        final frame = Completer<BrightonOutputFrame>();
        final subscription = output.watch(video).listen((value) {
          if (!frame.isCompleted &&
              request.accepts(value) &&
              value.evidence != BrightonFrameEvidence.renderedFirstFrame) {
            frame.complete(value);
          }
        });
        try {
          expect(await output.arm(video, request), true);
          final wait = Stopwatch()..start();
          while (!frame.isCompleted && wait.elapsedMilliseconds < 6000) {
            await tick();
          }
          expect(frame.isCompleted, true);
        } finally {
          await subscription.cancel();
          await output.disarm(video, request.ticket);
        }
        final activation = (playback.diagnostics['events'] as List)
            .cast<Map>()
            .where(
              (event) =>
                  event['type'] == 'activation' &&
                  event['resourceDigest'] == source.key.digest,
            )
            .last;
        rows.add({
          'index': i,
          'sourceDigest': source.key.digest,
          'frameRequest': request.toJson(),
          'postTakeFrame': (await frame.future).toJson(),
          'activation': activation,
          'readyMs': readyMs,
          'progressWaitMs': progressWatch.elapsedMilliseconds,
          'buffering': playback.progress.value.buffering,
          'dataCompleted':
              ((feed.diagnostics['dataPreload'] as Map)['completed'] as List)
                  .length,
          'recoveryAttempts': feed.selectedRecoveryAttempts,
          'progressMs':
              (playback.progress.value.position - start).inMilliseconds,
          'nativePlayers': state['players'],
          if (state['activeRanges'] != null)
            'activeRanges': state['activeRanges'],
          'activePlayerId': state['activePlayerId'],
        });
        debugPrintSynchronously(
          'BRIGHTON_TAIL_PROGRESS=${rows.length}:$i:$readyMs',
        );
      }

      final pager = find.byKey(const ValueKey('brighton-feed-pages'));
      try {
        await tester.pumpWidget(
          MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: ThemeData.dark(),
            home: Scaffold(
              body: BrightonFeedView<int>(
                controller: feed,
                overlayBuilder: (_, i, _) => IgnorePointer(
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: Text('${i + 1}/15'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await until(() => feed.items.length == 15);
        await check(0);
        final expectedHeads = [
          for (final i in [2, 3, 4]) feed.mediaBuilder(i).source.key.digest,
        ];
        if (!real) {
          await until(
            () =>
                ((feed.diagnostics['dataPreload'] as Map)['completed'] as List)
                    .toSet()
                    .containsAll(expectedHeads),
          );
        }
        report['plannedInitialDistantHeads'] = expectedHeads;
        for (var i = 1; i < 15; i++) {
          await tester.drag(
            pager,
            Offset(0, -tester.getSize(pager).height * .8),
          );
          await tester.pump();
          await check(i);
        }
        // Include a playback boundary before leaving the final page.
        await feed.seek(
          playback.progress.value.duration - const Duration(milliseconds: 100),
        );
        await tick(600);
        await tester.drag(pager, Offset(0, -tester.getSize(pager).height * .8));
        await tick();
        await until(() => metadata.length == 2 && !feed.loadingMore);
        expect(metadata.last['tailCheck'], true);
        report['afterTail'] = feed.diagnostics;
        for (var i = 13; i >= 0; i--) {
          await tester.drag(
            pager,
            Offset(0, tester.getSize(pager).height * .8),
          );
          await tester.pump();
          await check(i);
        }
        report['passed'] = true;
      } catch (error) {
        if (playback is BrightonIOSFeedPlayback) {
          await playback.snapshot(includeRanges: true);
        }
        if (playback is BrightonAndroidFeedPlayback) {
          await playback.snapshot();
        }
        report['error'] = error.toString();
        final pages = tester.widget<PageView>(pager).controller!;
        report['scroll'] = {
          'page': pages.page,
          'pixels': pages.position.pixels,
          'max': pages.position.maxScrollExtent,
          'scrolling': pages.position.isScrollingNotifier.value,
        };
        report['failure'] = feed.diagnostics;
        rethrow;
      } finally {
        await tester.pumpWidget(const SizedBox());
        await feed.close();
        feed.dispose();
        report['closed'] = true;
        binding.reportData = {'tailReverse': report};
        debugPrintSynchronously(
          'BRIGHTON_TAIL_REVERSE_JSON=${jsonEncode(report)}',
        );
      }
    },
  );
}
