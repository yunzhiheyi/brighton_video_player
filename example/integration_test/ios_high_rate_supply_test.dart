import 'dart:async';
import 'dart:convert';

import 'package:brighton_native_avfoundation/brighton_native_avfoundation.dart'
    as backend;
import 'package:brighton_native_avfoundation/feed_session.dart';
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
  testWidgets('single high-rate source progresses with delayed range headers', (
    tester,
  ) async {
    backend.AVFoundationVideoPlayer.registerWith();
    await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    final sample = decodeVideoSamples(
      const String.fromEnvironment('VIDEO_SAMPLES'),
    ).single;
    final source = MediaSource(
      key: ResourceKey(
        tenant: 'high-rate',
        permissionScope: 'test',
        contentId: '${DateTime.now().microsecondsSinceEpoch}',
        assetVersion: 'v1',
      ),
      uri: const bool.fromEnvironment('REAL_HIGH_RATE_SOURCE')
          ? Uri.parse(sample.url)
          : Uri.parse(
              sample.url,
            ).replace(queryParameters: {'mode': 'window_headers'}),
      expectedETag: sample.etag,
    );
    final feed = await BrightonIOSFeedSession.open(allowL3: false);
    final report = <String, Object?>{
      'scenario': 'single_high_rate_supply',
      'passed': false,
      'automaticPreload': false,
    };
    StreamSubscription<BrightonOutputFrame>? subscription;
    final output = BrightonAVFrameSource();
    Future<void> tick() async {
      await tester.pump(const Duration(milliseconds: 25));
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }

    try {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AnimatedBuilder(
              animation: feed,
              builder: (_, _) => feed.player == null
                  ? const SizedBox()
                  : Center(
                      child: AspectRatio(
                        aspectRatio: feed.player!.value.aspectRatio,
                        child: VideoPlayer(
                          feed.player!,
                          key: ValueKey(feed.player),
                        ),
                      ),
                    ),
            ),
          ),
        ),
      );
      final watch = Stopwatch()..start();
      var done = false;
      final activating = feed
          .activate(
            BrightonIOSFeedEntry(
              source: source,
              contentLength: sample.contentLength!,
            ),
          )
          .whenComplete(() => done = true);
      activating
          .then<void>((_) {}, onError: (Object _, StackTrace _) {})
          .ignore();
      while (!done && watch.elapsedMilliseconds < 25000) {
        await tick();
      }
      expect(done, true);
      final activation = await activating;
      expect(activation?['outcome'], 'committed');
      final readyMs = watch.elapsedMilliseconds;
      report.addAll({'readyMs': readyMs, 'activation': activation});
      final player = feed.player!;
      final frame = Completer<BrightonOutputFrame>();
      final endFrame = Completer<BrightonOutputFrame>();
      subscription = output.watch(player).listen((event) {
        if (event.ticket == 22001 && !frame.isCompleted) frame.complete(event);
        if (event.ticket == 22002 && !endFrame.isCompleted) {
          endFrame.complete(event);
        }
      });
      final request = BrightonFrameRequest(
        ticket: 22001,
        resourceDigest: source.key.digest,
        sessionId: 22,
        generation: 1,
        operationId: 1,
        surfaceGeneration: 1,
        target: const Duration(seconds: 1),
      );
      expect(await output.arm(player, request), true);
      final play = Stopwatch()..start();
      final trace = <Map<String, Object?>>[];
      var last = (await player.position)!.inMilliseconds;
      final start = last;
      var lastAdvanceAt = 0, longestGap = 0;
      var endArmed = false;
      while (last < player.value.duration.inMilliseconds - 100 &&
          play.elapsedMilliseconds < 15000) {
        await tick();
        final now = (await player.position)!.inMilliseconds;
        if (now > last) {
          lastAdvanceAt = play.elapsedMilliseconds;
        }
        final gap = play.elapsedMilliseconds - lastAdvanceAt;
        if (gap > longestGap) longestGap = gap;
        last = now;
        trace.add({'ms': play.elapsedMilliseconds, 'positionMs': now});
        if (frame.isCompleted && !endArmed) {
          endArmed = true;
          expect(
            await output.arm(
              player,
              BrightonFrameRequest(
                ticket: 22002,
                resourceDigest: source.key.digest,
                sessionId: 22,
                generation: 1,
                operationId: 2,
                surfaceGeneration: 1,
                target: const Duration(seconds: 2),
              ),
            ),
            true,
          );
        }
      }
      report.addAll({
        'playWallMs': play.elapsedMilliseconds,
        'nativeAdvanceMs': last - start,
        'longestNoAdvanceMs': longestGap,
        'trace': trace,
        'targetFrameSeen': frame.isCompleted,
        'endFrameSeen': endFrame.isCompleted,
      });
      expect(
        last,
        greaterThanOrEqualTo(player.value.duration.inMilliseconds - 100),
      );
      expect(frame.isCompleted, true);
      expect(endFrame.isCompleted, true);
      final native = await feed.snapshot(includeRanges: true);
      expect((native['players'] as List).length, 1);
      final stats = native['activeRanges'] as Map;
      expect(
        stats['playbackWindowBytes'] ?? 1048576,
        const int.fromEnvironment(
          'EXPECTED_PLAYBACK_WINDOW',
          defaultValue: 1048576,
        ),
      );
      if (stats['peakTransportBufferedBytes'] != null) {
        expect(
          stats['peakTransportBufferedBytes'],
          lessThanOrEqualTo(8 * 1048576),
        );
      }
      report.addAll({
        'passed': true,
        'readyMs': readyMs,
        'playWallMs': play.elapsedMilliseconds,
        'nativeAdvanceMs': last - start,
        'longestNoAdvanceMs': longestGap,
        'trace': trace,
        'frame': (await frame.future).toJson(),
        'endFrame': (await endFrame.future).toJson(),
        'activation': activation,
        'native': native,
      });
    } catch (error) {
      report['errorType'] = error.runtimeType.toString();
      report['diagnostics'] = feed.toJson();
      try {
        report['native'] = await feed.snapshot(includeRanges: true);
      } catch (_) {}
      rethrow;
    } finally {
      if (feed.player != null) {
        await output.disarm(feed.player!, 22001);
        await output.disarm(feed.player!, 22002);
      }
      await subscription?.cancel();
      await tester.pumpWidget(const SizedBox());
      await feed.close();
      report['closed'] = true;
      debugPrintSynchronously('BRIGHTON_HIGH_RATE_JSON=${jsonEncode(report)}');
    }
  });
}
