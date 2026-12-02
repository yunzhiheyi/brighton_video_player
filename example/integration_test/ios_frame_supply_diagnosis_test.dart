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
  testWidgets('single original clip supplies frames throughout playback', (
    tester,
  ) async {
    backend.AVFoundationVideoPlayer.registerWith();
    await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    final sample = decodeVideoSamples(
      const String.fromEnvironment('VIDEO_SAMPLES'),
    ).single;
    final source = MediaSource(
      key: ResourceKey(
        tenant: 'frame-supply-diagnosis',
        permissionScope: 'test',
        contentId: '${DateTime.now().microsecondsSinceEpoch}',
        assetVersion: 'v1',
      ),
      uri: Uri.parse(sample.url),
      expectedETag: sample.etag,
    );
    final feed = await BrightonIOSFeedSession.open(allowL3: false);
    final output = BrightonAVFrameSource();
    final frames = <Map<String, Object?>>[];
    final trace = <Map<String, Object?>>[];
    final report = <String, Object?>{
      'scenario': 'single_original_frame_supply',
      'passed': false,
      'automaticPreload': false,
      'frames': frames,
      'trace': trace,
      'physicalDeviceAcceptance': false,
      'visibleFrameAcceptance': 'not_evaluated',
    };
    StreamSubscription<BrightonOutputFrame>? subscription;
    var ticket = 23000;
    Future<void> tick() async {
      await tester.pump(const Duration(milliseconds: 25));
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }

    Future<void> arm() async {
      expect(
        await output.arm(
          feed.player!,
          BrightonFrameRequest(
            ticket: ++ticket,
            resourceDigest: source.key.digest,
            sessionId: 23,
            generation: 1,
            operationId: ticket,
            surfaceGeneration: 1,
          ),
        ),
        true,
      );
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
                        child: VideoPlayer(feed.player!),
                      ),
                    ),
            ),
          ),
        ),
      );
      final ready = Stopwatch()..start();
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
      while (!done && ready.elapsedMilliseconds < 25000) {
        await tick();
      }
      expect(done, true);
      report['activation'] = await activating;
      report['readyMs'] = ready.elapsedMilliseconds;
      final player = feed.player!;
      final durationMs = player.value.duration.inMilliseconds;
      report['durationMs'] = durationMs;
      final play = Stopwatch()..start();
      subscription = output.watch(player).listen((event) {
        frames.add({'observedMs': play.elapsedMilliseconds, ...event.toJson()});
      });
      await arm();
      var nextSnapshot = 0;
      var reachedEnd = false;
      int? clockEndMs;
      var pausedDuringHold = false;
      while (play.elapsedMilliseconds < 20000) {
        await tick();
        if (player.value.hasError) break;
        final observedPosition = await player.position;
        if (player.value.hasError) break;
        final position = observedPosition!.inMilliseconds;
        reachedEnd = position >= durationMs - 100;
        if (player.value.hasError) break;
        if (reachedEnd) clockEndMs ??= play.elapsedMilliseconds;
        if (play.elapsedMilliseconds >= nextSnapshot) {
          final state = await feed.snapshot(includeRanges: true);
          trace.add({
            'observedMs': play.elapsedMilliseconds,
            'nativePositionMs': position,
            'controllerBuffering': player.value.isBuffering,
            'players': state['players'],
            'ranges': state['activeRanges'],
          });
          if (const bool.fromEnvironment('PAUSE_DURING_BUFFER_HOLD') &&
              !pausedDuringHold &&
              (state['players'] as List).any(
                (p) => (p as Map)['bufferGateClosed'] == true,
              )) {
            pausedDuringHold = true;
            await feed.setPlaying(false);
            final pausedAt = (await player.position)!.inMilliseconds;
            final pause = Stopwatch()..start();
            while (pause.elapsedMilliseconds < 2500) {
              await tick();
            }
            final paused = await feed.snapshot(includeRanges: true);
            final p = (paused['players'] as List).single as Map;
            expect(paused['playingIntent'], false);
            expect(paused['audioOwnerPlayerId'], isNull);
            expect(p['rate'], 0);
            expect(p['muted'], true);
            expect(p['bufferGateClosed'], false);
            expect(
              (await player.position)!.inMilliseconds,
              closeTo(pausedAt, 80),
            );
            report['pauseDuringHold'] = paused;
            await feed.setPlaying(true);
          }
          nextSnapshot = play.elapsedMilliseconds + 200;
          await arm();
        }
        if (reachedEnd &&
            frames.any((f) => (f['ptsMs'] as num) >= durationMs - 200)) {
          break;
        }
      }
      report['playWallMs'] = play.elapsedMilliseconds;
      report['reachedEnd'] = reachedEnd;
      final nearEndFrames = frames.where(
        (f) => (f['ptsMs'] as num) >= durationMs - 200,
      );
      final nearEndMs = nearEndFrames.isEmpty
          ? null
          : nearEndFrames.first['observedMs'] as int;
      final lateMs = nearEndMs == null || clockEndMs == null
          ? null
          : (nearEndMs - clockEndMs).clamp(0, 20000);
      report['clockEndMs'] = clockEndMs;
      report['nearEndFrameMs'] = nearEndMs;
      report['videoAfterClockEndMs'] = lateMs;
      report['hasPlaybackError'] = player.value.hasError;
      report['native'] = await feed.snapshot(includeRanges: true);
      if (const bool.fromEnvironment('EXPECT_BUFFER_TIMEOUT')) {
        expect(player.value.hasError, true);
        final native = report['native'] as Map;
        final events = (native['events'] as List).cast<Map>();
        final held = events.firstWhere((e) => e['type'] == 'buffer_held');
        final failed = events.singleWhere(
          (e) => e['type'] == 'buffer_timed_out',
        );
        final elapsed =
            (failed['nativeUptimeMs'] as num) - (held['nativeUptimeMs'] as num);
        expect(elapsed, inInclusiveRange(8000, 9500));
        report['boundedBufferWaitMs'] = elapsed;
        // A play intent must not resurrect a failed decoder; retry must reopen.
        await feed.setPlaying(true);
        final stoppedAt =
            ((native['players'] as List).single as Map)['positionMs'] as num;
        final late = Stopwatch()..start();
        while (late.elapsedMilliseconds < 1500) {
          await tick();
        }
        final after = await feed.snapshot();
        final p = (after['players'] as List).single as Map;
        expect(p['rate'], 0);
        expect(p['muted'], true);
        expect(p['supplyEnabled'], false);
        expect(p['positionMs'], closeTo(stoppedAt, 80));
        report['afterTimeout'] = after;
        report['passed'] = true;
        return;
      }
      expect(player.value.hasError, false);
      if (const bool.fromEnvironment('PAUSE_DURING_BUFFER_HOLD')) {
        expect(pausedDuringHold, true);
      }
      expect(reachedEnd, true);
      expect(frames.any((f) => (f['ptsMs'] as num) >= 800), true);
      expect(frames.any((f) => (f['ptsMs'] as num) >= 1800), true);
      expect(lateMs, isNotNull);
      // Allow observation/pumping jitter, but never seconds of video arriving
      // after the clock already reported completion.
      expect(lateMs, lessThanOrEqualTo(500));
      report['passed'] = true;
    } catch (error) {
      report['errorType'] = error.runtimeType.toString();
      try {
        report['native'] = await feed.snapshot(includeRanges: true);
      } catch (_) {}
      rethrow;
    } finally {
      if (feed.player != null) await output.disarm(feed.player!, ticket);
      await subscription?.cancel();
      await tester.pumpWidget(const SizedBox());
      await feed.close();
      report['closed'] = true;
      debugPrintSynchronously(
        'BRIGHTON_FRAME_SUPPLY_JSON=${jsonEncode(report)}',
      );
    }
  });
}
