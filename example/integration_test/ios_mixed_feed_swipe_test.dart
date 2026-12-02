import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'package:brighton_native_avfoundation/brighton_native_avfoundation.dart';
import 'package:brighton_native_avfoundation/feed_playback.dart';
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_native_avfoundation/range_cache.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_example/ios_feed_demo_page.dart';
import 'package:brighton_video_player_example/native_feed_demo_page.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';

import 'feed_demo_probe.dart';

// Match ProcessInfo.systemUptime and the loopback server's mach_absolute_time.
final _clock = DynamicLibrary.process()
    .lookupFunction<Uint64 Function(Int32), int Function(int)>(
      'clock_gettime_nsec_np',
    );
double uptimeMs() => _clock(8) / 1e6; // Darwin CLOCK_UPTIME_RAW.

// Causal control only. Keep the native three-slot engine and selected path,
// while removing neighbour requests from the shared link.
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
  testWidgets('mixed Housebell burst, reversal and tail return', (
    tester,
  ) async {
    AVFoundationVideoPlayer.registerWith();
    await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    final samples = decodeVideoSamples(
      const String.fromEnvironment('VIDEO_SAMPLES'),
    );
    expect(samples.length, 15);
    expect(
      tester.view.physicalSize.height,
      greaterThan(tester.view.physicalSize.width),
    );
    final pager = find.byKey(const ValueKey('brighton-feed-pages'));
    Future<void> tick() async {
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 15));
    }

    Future<void> until(bool Function() check) async {
      final watch = Stopwatch()..start();
      while (!check() && watch.elapsed < const Duration(seconds: 25)) {
        await tick();
      }
      expect(check(), true);
    }

    const attributionReverseOnly = bool.fromEnvironment(
      'ATTRIBUTION_REVERSE_ONLY',
    );
    final selectedOnly = const bool.fromEnvironment('DIAGNOSE_SELECTED_ONLY')
        ? _SelectedOnlyPlayback()
        : null;
    await tester.pumpWidget(
      MaterialApp(
        home: selectedOnly == null
            ? IOSFeedDemoPage(
                samples: samples,
                initialIndex: attributionReverseOnly ? 8 : 0,
              )
            : NativeFeedDemoPage(
                samples: samples,
                playback: selectedOnly,
                initialIndex: attributionReverseOnly ? 8 : 0,
                snapshot: selectedOnly.snapshot,
                disableL3: selectedOnly.disableL3,
              ),
      ),
    );
    await until(() => demoReady(tester));
    final feed = demoFeed(tester)!;
    final playback = feed.playback as BrightonIOSFeedPlayback;
    final pages = tester.widget<PageView>(pager).controller!;
    final height = tester.getSize(pager).height;
    Future<void> drag(int direction) async {
      final gesture = await tester.startGesture(tester.getCenter(pager));
      await gesture.moveBy(Offset(0, -direction * height * .25));
      await tester.pump(const Duration(milliseconds: 16));
      await gesture.moveBy(Offset(0, -direction * height * .55));
      await gesture.up();
    }

    // Independent leases observe already published bytes without requesting media.
    final observed = <int, BrightonIOSRangeLease>{};
    const preparedTargets = bool.fromEnvironment('PREPARED_REVERSE_TARGETS');
    const preseedIndex = bool.fromEnvironment('PRESEED_LONG_CLIP_INDEX');
    const diagnose =
        bool.fromEnvironment('DIAGNOSE_REVERSE_START') ||
        preparedTargets ||
        preseedIndex;
    var ticket = 29000;
    Future<bool> waitForDecodedTarget(int index) async {
      final media = feed.mediaBuilder(samples[index]);
      final watch = Stopwatch()..start();
      while (!playback.isReady(media) &&
          watch.elapsed < const Duration(seconds: 25)) {
        await tick();
      }
      if (!playback.isReady(media)) {
        await playback.snapshot();
        final diagnostics = playback.diagnostics;
        final miss = {
          'source': index + 1,
          'events': (diagnostics['events'] as List)
              .whereType<Map>()
              .where((e) => e['resourceDigest'] == media.source.key.digest)
              .toList(),
          'native': diagnostics['native'],
        };
        debugPrintSynchronously(
          'BRIGHTON_PREPARATION_MISS=${jsonEncode(miss)}',
        );
      }
      return playback.isReady(media);
    }

    Future<void> stopAt(String scenario, int index) async {
      final item = samples[index];
      final media = feed.mediaBuilder(item);
      final digest = media.source.key.digest;
      final from = pages.page!.round();
      final direction = (index - from).sign;
      expect(direction, isNot(0));
      final gestures = <int>[];
      var lastDown = 0.0;
      var slotReady = false;
      int? cachedBeforeDrag;
      bool? readyAfterWait;
      int? preparationWaitMs;
      double? preparationWaitStartUptimeMs;
      final waitForTarget = scenario.startsWith('wait_for_target_');
      for (var step = 0; step < (index - from).abs(); step++) {
        if (step > 0) {
          await tester.pump();
          await Future<void>.delayed(const Duration(milliseconds: 100));
          await tester.pump();
        }
        final observer = observed[index];
        if (step == (index - from).abs() - 1 && observer != null) {
          cachedBeforeDrag = (await observer.stats()).cachedBytes;
          if (waitForTarget) {
            preparationWaitStartUptimeMs = uptimeMs();
            final waiting = Stopwatch()..start();
            readyAfterWait = await waitForDecodedTarget(index);
            preparationWaitMs = waiting.elapsedMilliseconds;
          }
        }
        lastDown = uptimeMs();
        slotReady = playback.isReady(media);
        await drag(direction);
        gestures.add(pages.page!.round());
      }
      final release = uptimeMs();
      expect(gestures, [
        for (var i = from + direction; i != index + direction; i += direction)
          i,
      ]);
      final row = <String, Object?>{
        'scenario': scenario,
        'source': index + 1,
        'id': item.id,
        'gesturePages': gestures,
        'resourceDigest': digest,
        if (waitForTarget)
          'cachedBeforeWait': cachedBeforeDrag
        else
          'cachedBeforeDrag': ?cachedBeforeDrag,
        'readyAfterWait': ?readyAfterWait,
        'preparationWaitMs': ?preparationWaitMs,
        'preparationWaitStartUptimeMs': ?preparationWaitStartUptimeMs,
        'lastDownMs': lastDown,
        'releaseMs': release,
        'readyBeforeLastDrag': slotReady,
      };
      try {
        double? settled, ready;
        await until(() {
          if (!pages.position.isScrollingNotifier.value &&
              pages.page!.round() == index) {
            settled ??= uptimeMs();
          }
          if (feed.index == index &&
              demoReady(tester) &&
              find
                  .byKey(ValueKey('brighton-feed-video-$index'))
                  .evaluate()
                  .isNotEmpty) {
            ready ??= uptimeMs();
          }
          return settled != null && ready != null;
        });
        final activation = (playback.diagnostics['events'] as List)
            .whereType<Map>()
            .lastWhere(
              (e) => e['type'] == 'activation' && e['resourceDigest'] == digest,
            );
        final provided = (activation['providedUptimeMs'] as num).toDouble();
        expect(activation['outcome'], 'committed');
        if (scenario == 'wait_for_target_5' &&
            const bool.fromEnvironment('REQUIRE_PREDICTED_TAKE')) {
          expect(readyAfterWait, true);
          expect(slotReady, true);
          expect(activation['path'], 'l3_reuse');
          final prepared = (playback.diagnostics['events'] as List)
              .whereType<Map>()
              .lastWhere(
                (e) => e['type'] == 'prepared' && e['resourceDigest'] == digest,
              );
          expect(activation['playerId'], prepared['playerId']);
        }
        if (scenario == 'prepared_control') {
          expect(slotReady, true);
          expect(activation['path'], 'l3_reuse');
        }
        expect(provided, inInclusiveRange(lastDown - 1, ready! + 1));
        row.addAll({
          'settledMs': settled,
          'readyObservedMs': ready,
          'releaseToTextureMs': provided - release,
          'settledToTextureMs': (provided - settled!).clamp(0, double.infinity),
          'activation': activation,
        });
        final video = tester
            .widget<VideoPlayer>(find.byType(VideoPlayer))
            .controller;
        final start = (await video.position)!.inMilliseconds;
        final frames = <Map<String, Object?>>[];
        row['frames'] = frames;
        final output = BrightonAVFrameSource();
        // Sample twice inside the shortest (2.2 s) clip, before its loop boundary.
        final shortTail =
            scenario == 'to_tail' &&
            const bool.fromEnvironment('SHORT_TAIL_DWELL');
        final observations =
            index == 4 && const bool.fromEnvironment('LONG_REVERSE_OBSERVATION')
            ? [350, 950, 1950, 2950, 3950, 4950]
            : shortTail
            ? [80, 450]
            : [350, 950];
        for (final offset in observations) {
          final wait = Stopwatch()..start();
          var position = start;
          while (position - start < offset &&
              wait.elapsed < const Duration(seconds: 5)) {
            await tick();
            position = (await video.position)!.inMilliseconds;
          }
          expect(position - start, greaterThanOrEqualTo(offset));
          final request = BrightonFrameRequest(
            ticket: ++ticket,
            resourceDigest: digest,
            sessionId: 29,
            generation: 1,
            operationId: ticket,
            surfaceGeneration: 1,
            target: Duration(milliseconds: position + 160),
          );
          final result = Completer<BrightonOutputFrame>();
          final sub = output.watch(video).listen((frame) {
            if (!result.isCompleted && request.accepts(frame)) {
              result.complete(frame);
            }
          });
          try {
            expect(await output.arm(video, request), true);
            await until(() => result.isCompleted);
            frames.add((await result.future).toJson());
          } finally {
            await sub.cancel();
            await output.disarm(video, request.ticket);
          }
        }
        expect(
          (frames.last['ptsMs'] as num) - (frames.first['ptsMs'] as num),
          greaterThan(200),
        );
        expect(feed.playbackError, isNull);
        await playback.snapshot(includeRanges: true);
        final native = playback.diagnostics['native'] as Map;
        final players = (native['players'] as List).cast<Map>();
        expect(players.length, lessThanOrEqualTo(3));
        final active = players.singleWhere(
          (p) => p['playerId'] == native['activePlayerId'],
        );
        expect(active['resourceDigest'], digest);
        expect(native['audioOwnerPlayerId'], active['playerId']);
        for (final p in players.where((p) => p != active)) {
          expect(p['muted'], true);
          expect(p['rate'], 0);
        }
        row.addAll({
          if (diagnose && observed.containsKey(index))
            'recentTargetEvents': (playback.diagnostics['events'] as List)
                .whereType<Map>()
                .where((e) => e['resourceDigest'] == digest)
                .toList(),
          if (diagnose) 'nativeEvents': native['events'],
          'active': active,
          'ranges': native['activeRanges'],
          'recoveryAttempts': feed.selectedRecoveryAttempts,
          'passed': true,
        });
      } finally {
        debugPrintSynchronously('BRIGHTON_MIXED_ROW=${jsonEncode(row)}');
      }
    }

    try {
      if (diagnose) {
        for (final index in [4, 13]) {
          final media = feed.mediaBuilder(samples[index]);
          observed[index] = await BrightonIOSRangeCache().register(
            media.source,
            contentLength: media.contentLength,
          );
        }
      }
      if (preseedIndex) {
        final lease = observed[4]!;
        final offset = ((lease.contentLength - 1) ~/ 65536 - 3) * 65536;
        await lease
            .prefetch(offset: offset, length: lease.contentLength - offset)
            .done;
      }
      if (!attributionReverseOnly) await stopAt('forward_burst', 8);
      if (preparedTargets) {
        await stopAt('reverse_to_neighbour', 5);
        await stopAt('wait_for_target_5', 4);
      } else {
        await stopAt('reverse_burst', 4);
        if (const bool.fromEnvironment('ONLY_REVERSE_CHECK')) return;
      }
      await stopAt('adjacent_reverse', 3);
      await stopAt('to_tail', 14);
      await drag(1);
      await until(() => feed.tailChecked && !feed.loadingMore);
      expect(feed.index, 14);
      await stopAt(preparedTargets ? 'wait_for_target_14' : 'tail_return', 13);
      await stopAt('return_burst', 8);
      await stopAt('adjacent_after_return', 7);
      // A positive control, measured separately from unassisted browsing.
      await until(() => playback.isReady(feed.mediaBuilder(samples[6])));
      await stopAt('prepared_control', 6);
    } finally {
      for (final lease in observed.values) {
        await lease.release();
      }
      await feed.close();
      await tester.pumpWidget(const SizedBox());
    }
  });
}
