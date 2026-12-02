import 'feed_demo_probe.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:brighton_native_android/frame_source.dart';
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_example/main.dart' as app;
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Housebell sources play through real portrait up/down swipes', (
    tester,
  ) async {
    final samples = decodeVideoSamples(
      const String.fromEnvironment('VIDEO_SAMPLES'),
    );
    expect(samples.length, greaterThanOrEqualTo(12));
    expect(const bool.fromEnvironment('DEMO_START_FEED'), isTrue);
    for (final sample in samples) {
      expect(Uri.parse(sample.url).host.endsWith('.cloud'), isTrue);
      expect(sample.contentLength, isNotNull);
      expect(sample.etag, isNotNull);
    }
    final rows = <Map<String, Object?>>[];
    final report = <String, Object?>{
      'schema': 1,
      'slotBudget': 3,
      'platform': Platform.operatingSystem,
      'sourcePage': 'https://www.housebell.com/property/video',
      'planned': samples.length,
      'rows': rows,
      'visibleFrameAcceptance': 'not_evaluated',
      'physicalDeviceAcceptance': false,
      'performanceAcceptance': false,
    };
    void publish() => debugPrintSynchronously(
      'BRIGHTON_HOUSEBELL_SWIPE_JSON=${jsonEncode(report)}',
    );
    Future<bool> waitFor(bool Function() check, {int seconds = 25}) async {
      final watch = Stopwatch()..start();
      while (!check() && watch.elapsed < Duration(seconds: seconds)) {
        await tester.pump(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      return check();
    }

    VideoPlayerController? currentPlayer() {
      final found = find.byType(VideoPlayer).evaluate();
      return found.length == 1
          ? (found.single.widget as VideoPlayer).controller
          : null;
    }

    Future<Map<String, dynamic>> diagnostics() async {
      await tester.tap(find.byTooltip('复制接管记录'));
      await tester.pump(const Duration(milliseconds: 100));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      return jsonDecode(data!.text!) as Map<String, dynamic>;
    }

    await app.main();
    expect(
      await waitFor(
        () => find
            .byKey(const ValueKey('brighton-feed-pages'))
            .evaluate()
            .isNotEmpty,
      ),
      isTrue,
    );
    final pager = find.byKey(const ValueKey('brighton-feed-pages'));
    final height = tester.getSize(pager).height;
    var textureMoved = false;
    Future<void> playAll() async {
      for (var index = 0; index < samples.length; index++) {
        final row = <String, Object?>{
          'index': index,
          'resourceDigest': samples[index].toDemoSource().key.digest,
          'passed': false,
        };
        rows.add(row);
        try {
          final ready = await waitFor(
            () =>
                find
                    .byKey(ValueKey('brighton-feed-video-$index'))
                    .evaluate()
                    .isNotEmpty &&
                demoReady(tester),
          );
          if (!ready) throw StateError('activation_not_ready');
          final player = currentPlayer()!;
          final start = await player.position;
          var end = start;
          var advanceMs = 0;
          final progressWatch = Stopwatch()..start();
          while (advanceMs < 500 && progressWatch.elapsedMilliseconds < 2500) {
            await tester.pump(const Duration(milliseconds: 50));
            await Future<void>.delayed(const Duration(milliseconds: 50));
            end = await player.position;
            advanceMs = start == null || end == null
                ? 0
                : end.inMilliseconds -
                      start.inMilliseconds +
                      (end < start && player.value.isLooping
                          ? player.value.duration.inMilliseconds
                          : 0);
          }
          final BrightonFrameSource output = Platform.isAndroid
              ? BrightonAndroidFrameSource(
                  observationWindow: const Duration(seconds: 5),
                )
              : BrightonAVFrameSource(
                  observationWindow: const Duration(seconds: 5),
                );
          final target =
              ((end?.inMilliseconds ?? 0) + 250) %
              player.value.duration.inMilliseconds;
          final request = BrightonFrameRequest(
            ticket: 7000 + index,
            resourceDigest: samples[index].toDemoSource().key.digest,
            sessionId: 1,
            generation: index + 1,
            operationId: 1,
            surfaceGeneration: 1,
            target: Duration(milliseconds: target),
          );
          final nextFrame = Completer<BrightonOutputFrame>();
          final subscription = output.watch(player).listen((frame) {
            if (!nextFrame.isCompleted &&
                request.accepts(frame) &&
                frame.evidence != BrightonFrameEvidence.renderedFirstFrame) {
              nextFrame.complete(frame);
            }
          });
          BrightonOutputFrame? freshFrame;
          try {
            if (await output.arm(player, request) &&
                await waitFor(() => nextFrame.isCompleted, seconds: 6)) {
              freshFrame = await nextFrame.future;
            }
          } finally {
            await subscription.cancel();
            await output.disarm(player, request.ticket);
          }
          final data = await diagnostics();
          final native = data['native'] as Map;
          final players = (native['players'] as List).cast<Map>();
          final active = players.singleWhere(
            (p) => p['playerId'] == native['activePlayerId'],
          );
          row.addAll({
            'nativeStartMs': start?.inMilliseconds,
            'nativeEndMs': end?.inMilliseconds,
            'nativeAdvanceMs': advanceMs,
            'frameRequest': request.toJson(),
            'postTakeFrame': freshFrame?.toJson(),
            'progressObservationMs': progressWatch.elapsedMilliseconds,
            'looping': player.value.isLooping,
            'rotationCorrection': player.value.rotationCorrection,
            'presentationSize': [
              player.value.size.width,
              player.value.size.height,
            ],
            'durationMs': player.value.duration.inMilliseconds,
            'native': native,
            'activation': (data['events'] as List)
                .cast<Map>()
                .where(
                  (event) =>
                      event['type'] == 'activation' &&
                      event['resourceDigest'] == row['resourceDigest'],
                )
                .lastOrNull,
            'passed':
                start != null &&
                end != null &&
                advanceMs >= 500 &&
                freshFrame != null &&
                players.length <= 3 &&
                active['resourceDigest'] == row['resourceDigest'],
          });
        } catch (error) {
          row['failureType'] = error.runtimeType.toString();
          try {
            row['native'] = (await diagnostics())['native'];
          } catch (_) {
            row['diagnosticsUnavailable'] = true;
          }
        }
        publish();
        if (row['passed'] != true) break;
        if (index + 1 < samples.length) {
          // Wait briefly for L3 where supported; absence remains in the report.
          await waitFor(() => demoNeighbourReady(tester), seconds: 4);
          final texture = find.byKey(ValueKey('brighton-feed-video-$index'));
          final start = texture.evaluate().isEmpty
              ? null
              : tester.getTopLeft(texture).dy;
          final gesture = await tester.startGesture(tester.getCenter(pager));
          await gesture.moveBy(Offset(0, -height * .25));
          await tester.pump(const Duration(milliseconds: 50));
          if (start != null && texture.evaluate().isNotEmpty) {
            textureMoved |= tester.getTopLeft(texture).dy < start - height * .1;
          }
          await gesture.moveBy(Offset(0, -height * .55));
          await gesture.up();
          await tester.pump(const Duration(milliseconds: 400));
        }
      }
    }

    if (const bool.fromEnvironment('PROFILE_FEED')) {
      await binding.watchPerformance(
        playAll,
        reportKey: 'housebell_sequence_frames',
      );
      report['flutterFrames'] =
          binding.reportData?['housebell_sequence_frames'];
      report['frameTimingScope'] =
          'whole_sequence_including_playback_checks_and_swipes_on_emulator';
    } else {
      await playAll();
    }
    final allPlayed =
        rows.length == samples.length &&
        rows.every((row) => row['passed'] == true);
    if (allPlayed) await tester.drag(pager, Offset(0, height * .8));
    final previous = samples.length - 2;
    final reversed =
        allPlayed &&
        await waitFor(
          () =>
              find
                  .byKey(ValueKey('brighton-feed-video-$previous'))
                  .evaluate()
                  .isNotEmpty &&
              demoReady(tester),
        );
    final portrait =
        tester.view.physicalSize.height > tester.view.physicalSize.width;
    await tester.tap(find.byIcon(Icons.arrow_back));
    final released = await waitFor(
      () => find.text('Brighton Video Player').evaluate().isNotEmpty,
    );
    report.addAll({
      'passed': rows.where((r) => r['passed'] == true).length,
      'failed': rows.where((r) => r['passed'] != true).length,
      'notRun': samples.length - rows.length,
      'swipedUpAndDown': reversed,
      'textureMovesWithPage': textureMoved,
      'portrait': portrait,
      'releasedBeforeReturn': released,
    });
    publish();
    binding.reportData ??= <String, dynamic>{};
    binding.reportData!['housebell'] = report;
    await tester.pumpWidget(const SizedBox());
    expect(report['passed'], samples.length);
    expect(reversed && portrait && textureMoved && released, isTrue);
  }, timeout: const Timeout(Duration(minutes: 12)));
}
