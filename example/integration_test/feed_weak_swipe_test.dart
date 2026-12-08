import 'feed_demo_probe.dart';

// Fifteen logical identities of one original high-rate Housebell clip, with
// controlled HTTP delays. This is not fifteen distinct public media samples.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:brighton_native_android/frame_source.dart';
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_native_avfoundation/brighton_native_avfoundation.dart'
    as ios_backend;
import 'package:brighton_native_android/brighton_native_android.dart'
    as android_backend;
import 'package:brighton_video_player_example/ios_feed_demo_page.dart';
import 'package:brighton_video_player_example/android_feed_demo_page.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    if (Platform.isIOS) ios_backend.AVFoundationVideoPlayer.registerWith();
    if (Platform.isAndroid) android_backend.AndroidVideoPlayer.registerWith();
    await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
  });
  final rows = <Map<String, Object?>>[];
  final report = <String, Object?>{
    'schema': 1,
    'slotBudget': 3,
    'buildMode': kProfileMode ? 'profile' : 'debug',
    'platform': Platform.operatingSystem,
    'scenario': 'controlled_weak_feed_bursts',
    'planned': 3,
    'rows': rows,
    'preloadReadyWaitMs': 0,
    'visibleFrameAcceptance': 'not_evaluated',
    'physicalDeviceAcceptance': false,
    'performanceAcceptance': false,
  };
  void save() {
    // Android profile logcat truncates long lines. The driver transports the
    // complete structured report; console output is only a bounded progress row.
    binding.reportData = {'fastSwipeReport': report};
    if (kProfileMode) {
      debugPrintSynchronously(
        'BRIGHTON_FAST_SWIPE_PROFILE=${jsonEncode({
          'completed': rows.length,
          'rows': [
            for (final row in rows) {'gapMs': row['gestureGapMs'], 'passed': row['passed'], 'actualGapsMs': row['actualGestureGapsMs'], 'stopToReadyMs': row['stopToReadyObservationMs']},
          ],
        })}',
      );
    } else {
      debugPrintSynchronously('BRIGHTON_WEAK_SWIPE_JSON=${jsonEncode(report)}');
    }
  }

  for (final interval in [100, 200, 300]) {
    testWidgets(
      'controlled weak portrait burst with ${interval}ms gesture gaps',
      (tester) async {
        final samples = decodeVideoSamples(
          const String.fromEnvironment('VIDEO_SAMPLES'),
        );
        expect(samples.length, greaterThanOrEqualTo(12));
        final row = <String, Object?>{
          'gestureGapMs': interval,
          'plannedGestures': 20,
          'completedGestures': 0,
          'passed': false,
        };
        rows.add(row);
        VideoPlayerController? player() {
          final found = find.byType(VideoPlayer).evaluate();
          return found.length == 1
              ? (found.single.widget as VideoPlayer).controller
              : null;
        }

        Future<void> tick([int ms = 30]) async {
          await tester.pump(Duration(milliseconds: ms));
          await Future<void>.delayed(Duration(milliseconds: ms));
        }

        Future<void> until(bool Function() ready, {int seconds = 25}) async {
          final watch = Stopwatch()..start();
          while (!ready() && watch.elapsed < Duration(seconds: seconds)) {
            await tick();
          }
          expect(ready(), isTrue);
        }

        Future<Map<String, dynamic>> diagnostics() async {
          // Copy includes an asynchronous native snapshot. Wait for the fresh
          // export rather than reading a null or previous clipboard value.
          await Clipboard.setData(const ClipboardData(text: ''));
          await tester.tap(find.byTooltip('复制接管记录'));
          final watch = Stopwatch()..start();
          while (watch.elapsedMilliseconds < 2000) {
            await tick(40);
            final copied = await Clipboard.getData(
              Clipboard.kTextPlain,
            ).timeout(const Duration(seconds: 2));
            if (copied?.text?.isNotEmpty == true) {
              return jsonDecode(copied!.text!) as Map<String, dynamic>;
            }
          }
          throw StateError('Fresh native report was not copied');
        }

        final pager = find.byKey(const ValueKey('brighton-feed-pages'));
        var returned = false;
        bool? releaseReceipt;
        try {
          await tester.pumpWidget(
            MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: ThemeData.dark(),
              home: Builder(
                builder: (context) => Scaffold(
                  body: TextButton(
                    onPressed: () async {
                      releaseReceipt = await Navigator.of(context).push<bool>(
                        MaterialPageRoute(
                          builder: (_) => Platform.isIOS
                              ? IOSFeedDemoPage(samples: samples)
                              : AndroidFeedDemoPage(samples: samples),
                        ),
                      );
                    },
                    child: const Text('Open Feed'),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('Open Feed'));
          await tester.pump();
          await until(
            () =>
                pager.evaluate().isNotEmpty &&
                player() != null &&
                demoReady(tester),
          );
          final view = tester.widget<PageView>(pager);
          final pages = view.controller!;
          final height = tester.getSize(pager).height;
          final gestureTargets = <int>[];
          final actualGaps = <int>[];
          final directions = [
            ...List.filled(10, 1),
            ...List.filled(6, -1),
            ...List.filled(4, 1),
          ];
          final stopped = Stopwatch();
          var textureMoved = false;
          final snapshots = <Map<String, dynamic>>[];
          // No waiting for a predicted item to become ready between gestures.
          for (var step = 0; step < directions.length; step++) {
            final direction = directions[step];
            final selected = (pages.page ?? 0).round();
            final texture = find.byKey(
              ValueKey('brighton-feed-video-$selected'),
            );
            final top = texture.evaluate().isEmpty
                ? null
                : tester.getTopLeft(texture).dy;
            final gesture = await tester.startGesture(tester.getCenter(pager));
            await gesture.moveBy(Offset(0, -direction * height * .25));
            await tester.pump(const Duration(milliseconds: 16));
            if (top != null && texture.evaluate().isNotEmpty) {
              textureMoved |=
                  (tester.getTopLeft(texture).dy - top).abs() > height * .1;
            }
            await gesture.moveBy(Offset(0, -direction * height * .55));
            await gesture.up();
            if (step == directions.length - 1) {
              stopped.start();
            } else {
              final gap = Stopwatch()..start();
              await tester.pump();
              final remaining = interval - gap.elapsedMilliseconds;
              if (remaining > 0) {
                await Future<void>.delayed(Duration(milliseconds: remaining));
              }
              await tester.pump();
              actualGaps.add(gap.elapsedMilliseconds);
            }
            gestureTargets.add((pages.page ?? 0).round());
            row['completedGestures'] = gestureTargets.length;
          }
          await until(
            () => !pages.position.isScrollingNotifier.value,
            seconds: 3,
          );
          final target = pages.page!.round();
          row['stopToScrollSettledMs'] = stopped.elapsedMilliseconds;
          row['finalIndex'] = target;
          row['gestureTargets'] = gestureTargets;
          row['actualGestureGapsMs'] = actualGaps;
          expect(target, greaterThan(0));
          expect(gestureTargets.toSet().length, greaterThanOrEqualTo(3));
          await until(
            () =>
                find
                    .byKey(ValueKey('brighton-feed-video-$target'))
                    .evaluate()
                    .isNotEmpty &&
                player() != null &&
                demoReady(tester),
          );
          final firstReadyMs = stopped.elapsedMilliseconds;
          final current = player()!;
          final start = (await current.position)!.inMilliseconds;
          // Native Feed owns play/pause. The controller value's polling timer
          // is not the playback clock; query the actual backend position.
          var end = start;
          final progress = Stopwatch()..start();
          while (end - start < 500 && progress.elapsedMilliseconds < 5000) {
            await tick();
            end = (await current.position)!.inMilliseconds;
          }
          expect(end - start, greaterThanOrEqualTo(500));
          final source = samples[target].toDemoSource();
          final targetMs = (end + 250) % current.value.duration.inMilliseconds;
          final request = BrightonFrameRequest(
            ticket: 13000 + interval,
            resourceDigest: source.key.digest,
            sessionId: interval,
            generation: 1,
            operationId: 1,
            surfaceGeneration: 1,
            target: Duration(milliseconds: targetMs),
          );
          final BrightonFrameSource output = Platform.isIOS
              ? BrightonAVFrameSource()
              : BrightonAndroidFrameSource();
          final frame = Completer<BrightonOutputFrame>();
          final sub = output.watch(current).listen((value) {
            if (!frame.isCompleted &&
                request.accepts(value) &&
                value.evidence != BrightonFrameEvidence.renderedFirstFrame) {
              frame.complete(value);
            }
          });
          try {
            expect(await output.arm(current, request), isTrue);
            await until(() => frame.isCompleted, seconds: 6);
            row['postStopFrame'] = (await frame.future).toJson();
            row['frameRequest'] = request.toJson();
          } finally {
            await sub.cancel();
            await output.disarm(current, request.ticket);
          }
          snapshots.add(await diagnostics());
          // Obsolete requests must not commit later or move the page back.
          await tick(700);
          expect(pages.page!.round(), target);
          snapshots.add(await diagnostics());
          for (final snap in snapshots) {
            final native = snap['native'] as Map;
            final players = (native['players'] as List).cast<Map>();
            expect(players.length, lessThanOrEqualTo(3));
            expect(snap['pendingWorkCount'], lessThanOrEqualTo(1));
            final active = players.singleWhere(
              (p) => p['playerId'] == native['activePlayerId'],
            );
            expect(active['resourceDigest'], source.key.digest);
            expect(native['playingIntent'], isTrue);
            expect(native['audioOwnerPlayerId'], active['playerId']);
            for (final standby in players.where(
              (p) => p['playerId'] != active['playerId'],
            )) {
              if (Platform.isIOS) {
                expect(standby['rate'], 0);
                expect(standby['muted'], isTrue);
              } else {
                expect(standby['playWhenReady'], isFalse);
                expect(standby['volume'], 0);
              }
            }
          }
          row.addAll({
            'gestureTargets': gestureTargets,
            'directions': directions,
            'actualGestureGapsMs': actualGaps,
            'finalIndex': target,
            'resourceDigest': source.key.digest,
            'stopToReadyObservationMs': firstReadyMs,
            'nativeStartMs': start,
            'nativeEndMs': end,
            'nativeAdvanceMs': end - start,
            'textureMovesWithPage': textureMoved,
            'portrait':
                tester.view.physicalSize.height >
                tester.view.physicalSize.width,
            'nativeSnapshots': snapshots,
          });
          expect(textureMoved, isTrue);
          await tester.tap(find.byIcon(Icons.arrow_back));
          await until(
            () =>
                find.text('Open Feed').evaluate().isNotEmpty &&
                releaseReceipt == true,
          );
          returned = true;
          row['releasedBeforeReturn'] = true;
          row['passed'] = true;
        } catch (error) {
          row['failureType'] = error.runtimeType.toString();
          row['pagerPresent'] = pager.evaluate().isNotEmpty;
          row['feedSwitching'] = demoFeed(tester)?.switching;
          try {
            row['failureDiagnostics'] = await diagnostics();
          } catch (_) {}
          row['videoWidgetCount'] = find.byType(VideoPlayer).evaluate().length;
          save();
          rethrow;
        } finally {
          if (!returned &&
              find.byIcon(Icons.arrow_back).evaluate().isNotEmpty) {
            await tester.tap(find.byIcon(Icons.arrow_back));
            await until(
              () =>
                  find.text('Open Feed').evaluate().isNotEmpty &&
                  releaseReceipt == true,
            );
          }
          await tester.pumpWidget(const SizedBox());
          save();
        }
      },
    );
  }
}
