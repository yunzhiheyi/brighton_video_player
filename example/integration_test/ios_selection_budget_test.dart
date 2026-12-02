import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:brighton_native_avfoundation/feed_playback.dart';
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';

// Isolate selected-item recovery from speculative traffic in this fault test.
// The normal five-video regression retains the production preload behaviour.
class _SelectedOnlyPlayback extends BrightonIOSFeedPlayback {
  @override
  Future<void> warm(BrightonFeedMedia media) async {}
  @override
  Future<bool> prefetchData(
    BrightonFeedMedia media,
    Future<void> cancelled,
  ) async => false;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const base = String.fromEnvironment('FAULT_BASE');
  const etag = String.fromEnvironment('FAULT_ETAG');
  const length = int.fromEnvironment('FAULT_LENGTH');
  const capped = bool.fromEnvironment('EXPECT_SHARED_BUDGET');
  const budgetMs = int.fromEnvironment(
    'EXPECTED_BUDGET_MS',
    defaultValue: 12000,
  );
  const filter = String.fromEnvironment('FAULT_CASES');
  var ticket = 42000;
  final run = DateTime.now().microsecondsSinceEpoch;
  for (final mode in ['never', 'recover9', 'recover13', 'pause', 'supersede']) {
    if (filter.isNotEmpty && !filter.split(',').contains(mode)) continue;
    testWidgets('native selected recovery: $mode', (t) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      final playback = _SelectedOnlyPlayback();
      final tag = '$run-$mode';
      final rows = <Map<String, Object?>>[];
      final report = <String, Object?>{
        'scenario': mode,
        'capped': capped,
        'budgetMs': capped ? budgetMs : null,
        'passed': false,
        'frames': rows,
      };
      final feed = BrightonFeedController<int>(
        playback: playback,
        itemId: (i) => '$tag-$i',
        mediaBuilder: (i) => BrightonFeedMedia(
          source: MediaSource(
            key: ResourceKey(
              tenant: 'budget42',
              permissionScope: 'fixture',
              contentId: '$tag-$i',
              assetVersion: 'v1',
            ),
            uri: Uri.parse('$base/video.mp4').replace(
              queryParameters: {
                'tag': '$tag-$i',
                'mode': i == 1
                    ? (mode == 'pause' || mode == 'supersede' ? 'never' : mode)
                    : 'good',
              },
            ),
            expectedETag: etag,
          ),
          contentLength: length,
        ),
        loadPage: (_) async =>
            const BrightonFeedPage(items: [0, 1, 2], hasMore: false),
      );
      Future<void> tick() async {
        await t.pump();
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      Future<void> until(bool Function() ready, {int maxMs = 30000}) async {
        final watch = Stopwatch()..start();
        while (!ready() && watch.elapsedMilliseconds < maxMs) {
          await tick();
        }
        expect(ready(), true);
      }

      Future<void> observe(int index) async {
        await until(
          () => !feed.switching && playback.activeItemId == '$tag-$index',
        );
        final video = t
            .widget<VideoPlayer>(find.byType(VideoPlayer))
            .controller;
        final origin = (await video.position)!.inMilliseconds;
        final firstFrame = rows.length;
        for (final offset in [350, 950]) {
          var position = (await video.position)!.inMilliseconds;
          final watch = Stopwatch()..start();
          while (position - origin < offset &&
              watch.elapsedMilliseconds < 5000) {
            await tick();
            position = (await video.position)!.inMilliseconds;
          }
          expect(position - origin, greaterThanOrEqualTo(offset));
          final request = BrightonFrameRequest(
            ticket: ++ticket,
            resourceDigest: feed.mediaBuilder(index).source.key.digest,
            sessionId: 42,
            generation: 1,
            operationId: ticket,
            surfaceGeneration: 1,
            target: Duration(milliseconds: position + 200),
          );
          final output = BrightonAVFrameSource(),
              result = Completer<BrightonOutputFrame>();
          final subscription = output.watch(video).listen((frame) {
            if (!result.isCompleted && request.accepts(frame)) {
              result.complete(frame);
            }
          });
          try {
            expect(await output.arm(video, request), true);
            await until(() => result.isCompleted, maxMs: 4000);
            rows.add((await result.future).toJson());
          } finally {
            await subscription.cancel();
            await output.disarm(video, request.ticket);
          }
        }
        expect(
          (rows.last['ptsMs'] as num) - (rows[firstFrame]['ptsMs'] as num),
          greaterThan(350),
        );
        await playback.snapshot(includeRanges: true);
        final state = playback.diagnostics['native'] as Map;
        expect((state['players'] as List).length, lessThanOrEqualTo(3));
        expect(state['audioOwnerPlayerId'], state['activePlayerId']);
        expect(feed.playbackError, isNull);
      }

      Future<void> release() async {
        final client = HttpClient();
        try {
          final response = await (await client.getUrl(
            Uri.parse('$base/_release?tag=$tag-1'),
          )).close();
          await response.drain<void>();
        } finally {
          client.close(force: true);
        }
      }

      try {
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonFeedView<int>(
                controller: feed,
                overlayBuilder: (_, item, _) => IgnorePointer(
                  child: Align(
                    alignment: Alignment.topLeft,
                    child: Text('$item'),
                  ),
                ),
              ),
            ),
          ),
        );
        await until(() => !feed.switching && playback.activeItemId == '$tag-0');
        expect(
          t.view.physicalSize.height,
          greaterThan(t.view.physicalSize.width),
        );
        final watch = Stopwatch()..start();
        await t.drag(
          find.byType(PageView),
          Offset(
            0,
            -t.view.physicalSize.height / t.view.devicePixelRatio * .72,
          ),
        );
        await until(() => feed.index == 1);
        if (mode == 'pause' || mode == 'supersede') {
          final delay = Stopwatch()..start();
          while (delay.elapsedMilliseconds < 500) {
            await tick();
          }
          if (mode == 'pause') {
            await feed.setPlaying(false);
            await until(() => !feed.switching);
            expect(playback.playingIntent, false);
            expect(feed.playbackError, isNull);
            report['cancelledAtMs'] = watch.elapsedMilliseconds;
            await release();
            var resumed = false;
            final resuming = feed
                .setPlaying(true)
                .whenComplete(() => resumed = true);
            resuming.ignore();
            // A texture take needs raster consumption while resume is pending.
            await until(() => resumed);
            await resuming;
            await observe(1);
          } else {
            await t.drag(
              find.byType(PageView),
              Offset(
                0,
                -t.view.physicalSize.height / t.view.devicePixelRatio * .72,
              ),
            );
            await until(() => feed.index == 2 && !feed.switching);
            await observe(2);
            report['latestReadyMs'] = watch.elapsedMilliseconds;
          }
        } else {
          await until(() => !feed.switching);
          await t.pump();
          report['selectionElapsedMs'] = watch.elapsedMilliseconds;
          report['errorType'] = feed.playbackError?.runtimeType.toString();
          report['recoveryAttempts'] = feed.selectedRecoveryAttempts;
          report['diagnosticsBeforeRetry'] = playback.diagnostics;
          if (mode == 'never' ||
              (mode == 'recover13' && capped && budgetMs <= 13000)) {
            expect(feed.playbackError, isA<FeedSupplyFailure>());
            expect(find.text('播放失败，点击重试'), findsOneWidget);
            if (mode == 'never') {
              expect(
                watch.elapsedMilliseconds,
                capped ? lessThan(budgetMs + 2000) : greaterThan(23000),
              );
            }
            await release();
            final retryWatch = Stopwatch()..start();
            await t.tap(find.text('播放失败，点击重试'));
            await tick();
            await observe(1);
            report['manualRetryWithFramesMs'] = retryWatch.elapsedMilliseconds;
          } else {
            expect(feed.playbackError, isNull);
            await observe(1);
          }
        }
        report['passed'] = true;
      } finally {
        if (report['passed'] != true) {
          try {
            await playback.snapshot(includeRanges: true);
            report['failureDiagnostics'] = feed.diagnostics;
            report['failureType'] = feed.playbackError?.runtimeType.toString();
          } catch (error) {
            report['diagnosticFailure'] = error.runtimeType.toString();
          }
        }
        debugPrintSynchronously('BRIGHTON_BUDGET_ROW=${jsonEncode(report)}');
        await feed.close();
        feed.dispose();
        playback.dispose();
        await t.pumpWidget(const SizedBox());
      }
    });
  }
}
