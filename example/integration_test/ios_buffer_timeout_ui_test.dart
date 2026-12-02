import 'dart:async';
import 'dart:convert';

import 'package:brighton_native_avfoundation/feed_playback.dart';
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('buffer timeout shows retry and reopens only after user retry', (
    tester,
  ) async {
    await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    final sample = decodeVideoSamples(
      const String.fromEnvironment('VIDEO_SAMPLES'),
    ).single;
    var healthy = false, hintSeen = false, slowRetry = false;
    const interruptRetry = bool.fromEnvironment('PAUSE_DURING_RETRY');
    var key = ResourceKey(
      tenant: 'buffer-timeout-ui',
      permissionScope: 'test',
      contentId: '${DateTime.now().microsecondsSinceEpoch}',
      assetVersion: 'v1',
    );
    final playback = BrightonIOSFeedPlayback();
    final feed = BrightonFeedController<int>(
      playback: playback,
      itemId: (_) => 'original',
      mediaBuilder: (_) => BrightonFeedMedia(
        source: MediaSource(
          key: key,
          uri: healthy
              ? Uri.parse(sample.url).replace(
                  queryParameters: slowRetry ? {'mode': 'slow_headers'} : {},
                )
              : Uri.parse(sample.url),
          expectedETag: sample.etag,
        ),
        contentLength: sample.contentLength!,
      ),
      loadPage: (_) async => const BrightonFeedPage(items: [0], hasMore: false),
    );
    final report = <String, Object?>{'passed': false};
    Future<void> tick() async {
      await tester.pump(const Duration(milliseconds: 50));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }

    try {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BrightonFeedView<int>(
              controller: feed,
              overlayBuilder: (_, _, _) => const SizedBox.shrink(),
            ),
          ),
        ),
      );
      final waiting = Stopwatch()..start();
      while (feed.playbackError == null &&
          waiting.elapsedMilliseconds < 25000) {
        await tick();
        final hint = find.ancestor(
          of: find.text('视频缓冲中'),
          matching: find.byType(AnimatedOpacity),
        );
        if (hint.evaluate().isNotEmpty) {
          hintSeen |= tester.widget<AnimatedOpacity>(hint).opacity == 1;
        }
      }
      // The error notification may arrive during the real-time delay after
      // pump; paint its scheduled widget update before inspecting the UI.
      await tester.pump();
      expect(hintSeen, true);
      expect(feed.playbackError, isNotNull);
      expect(find.text('播放失败，点击重试'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('brighton-feed-loading-track')),
        findsNothing,
      );
      await playback.snapshot();
      final failed = playback.diagnostics['native'] as Map;
      final failedPlayer = (failed['players'] as List).single as Map;
      expect(failedPlayer['rate'], 0);
      expect(failedPlayer['muted'], true);
      expect(failedPlayer['supplyEnabled'], false);
      report['failed'] = failed;
      report['bufferHintSeen'] = hintSeen;
      healthy = true;
      if (interruptRetry) {
        slowRetry = true;
        key = ResourceKey(
          tenant: 'buffer-timeout-ui',
          permissionScope: 'test',
          contentId: '${key.contentId}-retry',
          assetVersion: 'v1',
        );
      }
      await tester.tap(find.text('播放失败，点击重试'));
      Future<void>? resuming;
      var resumeDone = true;
      if (interruptRetry) {
        await tick();
        expect(feed.switching, true);
        await feed.setPlaying(false);
        expect(playback.playingIntent, false);
        expect(feed.switching, false);
        report['interruptedRetryActiveId'] = playback.activeItemId;
        report['interruptedRetryErrorCleared'] = feed.playbackError == null;
        slowRetry = false;
        resumeDone = false;
        resuming = feed.setPlaying(true).whenComplete(() => resumeDone = true);
        resuming
            .then<void>((_) {}, onError: (Object _, StackTrace _) {})
            .ignore();
      }
      final retry = Stopwatch()..start();
      while ((!resumeDone ||
              feed.switching ||
              playback.progress.value.position.inMilliseconds < 500) &&
          retry.elapsedMilliseconds < 10000) {
        await tick();
      }
      expect(resumeDone, true);
      await resuming;
      expect(feed.playbackError, isNull);
      expect(
        playback.progress.value.position.inMilliseconds,
        greaterThanOrEqualTo(500),
      );
      await playback.snapshot();
      final after = playback.diagnostics['native'] as Map;
      expect(after['activePlayerId'], isNot(failedPlayer['playerId']));
      expect(after['audioOwnerPlayerId'], after['activePlayerId']);
      final player = tester
          .widget<VideoPlayer>(find.byType(VideoPlayer))
          .controller;
      final output = BrightonAVFrameSource();
      final frame = Completer<BrightonOutputFrame>();
      final subscription = output.watch(player).listen((f) {
        if (!frame.isCompleted) frame.complete(f);
      });
      try {
        expect(
          await output.arm(
            player,
            BrightonFrameRequest(
              ticket: 24001,
              resourceDigest: key.digest,
              sessionId: 24,
              generation: 1,
              operationId: 1,
              surfaceGeneration: 1,
            ),
          ),
          true,
        );
        final evidence = Stopwatch()..start();
        while (!frame.isCompleted && evidence.elapsedMilliseconds < 3000) {
          await tick();
        }
        expect(frame.isCompleted, true);
        report['retryFrame'] = (await frame.future).toJson();
      } finally {
        await output.disarm(player, 24001);
        await subscription.cancel();
      }
      report['afterRetry'] = after;
      report['passed'] = true;
    } finally {
      await feed.close();
      await tester.pumpWidget(const SizedBox());
      feed.dispose();
      report['closed'] = true;
      debugPrintSynchronously('BRIGHTON_BUFFER_UI_JSON=${jsonEncode(report)}');
    }
  });
}
