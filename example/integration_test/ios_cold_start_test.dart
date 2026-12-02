import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:brighton_native_avfoundation/brighton_native_avfoundation.dart'
    as backend;
import 'package:brighton_native_avfoundation/feed_session.dart';
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_native_avfoundation/range_cache.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final report = <String, Object?>{
    'schema': 1,
    'platform': 'ios',
    'visibleFrameAcceptance': 'not_evaluated',
  };
  late VideoSample sample;
  setUpAll(() async {
    backend.AVFoundationVideoPlayer.registerWith();
    await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    sample = decodeVideoSamples(
      const String.fromEnvironment('VIDEO_SAMPLES'),
    )[const int.fromEnvironment('IOS_COLD_SAMPLE_INDEX')];
  });
  Future<void> tick(WidgetTester tester) async {
    await tester.pump(const Duration(milliseconds: 50));
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }

  void save(String key, Object? value) {
    report[key] = value;
    binding.reportData = {'coldStart': report};
    debugPrintSynchronously('BRIGHTON_IOS_COLD_JSON=${jsonEncode(report)}');
  }

  testWidgets('cold Feed starts real first source without an earlier player', (
    tester,
  ) async {
    final feed = await BrightonIOSFeedSession.open();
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
      final snapshots = <Object?>[];
      Map<String, Object?>? receipt;
      Object? failure;
      var done = false;
      unawaited(
        feed
            .activate(
              BrightonIOSFeedEntry(
                source: sample.toDemoSource(),
                contentLength: sample.contentLength!,
              ),
            )
            .then(
              (value) {
                receipt = value;
                done = true;
              },
              onError: (Object e) {
                failure = e;
                done = true;
              },
            ),
      );
      final watch = Stopwatch()..start();
      while (!done && watch.elapsed < const Duration(seconds: 18)) {
        await tick(tester);
        if (snapshots.isEmpty ||
            watch.elapsedMilliseconds ~/ 500 >= snapshots.length) {
          snapshots.add(await feed.snapshot());
        }
      }
      await tick(tester);
      save('feed', {
        'receipt': receipt,
        'failureType': failure?.runtimeType.toString(),
        'elapsedMs': watch.elapsedMilliseconds,
        'states': snapshots,
        'final': await feed.snapshot(),
        'history': feed.history,
        'rotationCorrection': feed.player?.value.rotationCorrection,
        'presentationSize': [
          feed.player?.value.size.width,
          feed.player?.value.size.height,
        ],
      });
      expect(receipt?['outcome'], 'committed');
      final start = await feed.player!.position;
      final continuation = <Object?>[];
      final progress = Stopwatch()..start();
      while (progress.elapsed < const Duration(seconds: 5) &&
          (await feed.player!.position)!.inMilliseconds <
              start!.inMilliseconds + 500) {
        await tick(tester);
        continuation.add(await feed.snapshot());
      }
      final end = await feed.player!.position;
      save('feedContinued', {
        'startMs': start?.inMilliseconds,
        'endMs': end?.inMilliseconds,
        'elapsedMs': progress.elapsedMilliseconds,
        'states': continuation,
      });
      expect(
        end!.inMilliseconds - start!.inMilliseconds,
        greaterThanOrEqualTo(500),
      );
    } finally {
      await feed.close();
      await tester.pumpWidget(const SizedBox());
    }
  });
  for (final range in [false, true]) {
    testWidgets(
      range
          ? 'range source streams real first source'
          : 'unmanaged direct control reports real first frame and playhead',
      (tester) async {
        BrightonIOSRangeLease? lease;
        VideoPlayerController? player;
        final output = BrightonAVFrameSource();
        StreamSubscription<BrightonOutputFrame>? subscription;
        final frames = <Map<String, Object?>>[];
        try {
          if (range) {
            lease = await BrightonIOSRangeCache().register(
              sample.toDemoSource(),
              contentLength: sample.contentLength!,
            );
          }
          const local = String.fromEnvironment('IOS_COLD_LOCAL_SOURCE');
          player = !range && local.isNotEmpty
              ? VideoPlayerController.file(File(local))
              : VideoPlayerController.networkUrl(
                  lease?.playbackUri ?? Uri.parse(sample.url),
                );
          await player.initialize().timeout(const Duration(seconds: 15));
          subscription = output
              .watch(player)
              .listen((frame) => frames.add(frame.toJson()));
          await output.arm(
            player,
            BrightonFrameRequest(
              ticket: 9101,
              resourceDigest: sample.toDemoSource().key.digest,
              sessionId: 1,
              generation: 1,
              operationId: 1,
              surfaceGeneration: 1,
            ),
          );
          await tester.pumpWidget(
            MaterialApp(
              home: Center(
                child: AspectRatio(
                  aspectRatio: player.value.aspectRatio,
                  child: VideoPlayer(player),
                ),
              ),
            ),
          );
          await player.play();
          final states = <Object?>[];
          for (var i = 0; i < 120; i++) {
            await tick(tester);
            if (i % 5 == 0) {
              states.add({
                'positionMs': (await player.position)?.inMilliseconds,
                'buffered': player.value.buffered
                    .map((r) => [r.start.inMilliseconds, r.end.inMilliseconds])
                    .toList(),
                'buffering': player.value.isBuffering,
                if (lease != null) 'ranges': (await lease.stats()).toJson(),
              });
            }
            if (frames.isNotEmpty &&
                ((await player.position)?.inMilliseconds ?? 0) >= 500) {
              break;
            }
          }
          final position = await player.position;
          save(range ? 'range' : 'direct', {
            'positionMs': position?.inMilliseconds,
            'frames': frames,
            'states': states,
          });
          // The unmanaged control retains AVPlayer's default waiting policy.
          // Record its actual clock, including a wait at zero; the managed Feed
          // above and native-range case must independently sustain playback.
          if (range) {
            expect(position?.inMilliseconds, greaterThanOrEqualTo(500));
          }
          expect(frames, isNotEmpty);
        } finally {
          await subscription?.cancel();
          if (player != null) {
            await output.disarm(player, 9101);
            await player.dispose();
          }
          await lease?.release();
          await tester.pumpWidget(const SizedBox());
        }
      },
    );
  }
}
