import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'package:brighton_native_avfoundation/brighton_native_avfoundation.dart';
import 'package:brighton_native_avfoundation/feed_playback.dart';
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_native_avfoundation/range_cache.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_example/ios_feed_demo_page.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';

import 'feed_demo_probe.dart';

final _clock = DynamicLibrary.process()
    .lookupFunction<Uint64 Function(Int32), int Function(int)>(
      'clock_gettime_nsec_np',
    );
double _uptime() => _clock(8) / 1e6;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final samples = decodeVideoSamples(
    const String.fromEnvironment('VIDEO_SAMPLES'),
  );
  final run = DateTime.now().microsecondsSinceEpoch;
  var ticket = 35000;
  setUpAll(() async {
    AVFoundationVideoPlayer.registerWith();
    await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    expect(samples.length, 5);
  });

  VideoSample fresh(VideoSample s, String tag) => VideoSample(
    id: '$run-$tag-${s.id}',
    title: s.title,
    url: s.url,
    contentLength: s.contentLength,
    etag: s.etag,
  );
  Future<void> tick(WidgetTester t) async {
    await t.pump();
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }

  Future<void> until(WidgetTester t, bool Function() ready) async {
    final watch = Stopwatch()..start();
    while (!ready() && watch.elapsedMilliseconds < 25000) {
      await tick(t);
    }
    expect(ready(), true);
  }

  Future<void> observe(
    WidgetTester t,
    BrightonIOSFeedPlayback playback,
    VideoSample sample,
    Map<String, Object?> row,
  ) async {
    final digest = sample.toDemoSource().key.digest;
    final activation = (playback.diagnostics['events'] as List)
        .whereType<Map>()
        .lastWhere(
          (e) => e['type'] == 'activation' && e['resourceDigest'] == digest,
        );
    expect(activation['outcome'], 'committed');
    expect((activation['ptsMs'] as num).abs(), lessThanOrEqualTo(200));
    row['activation'] = activation;
    row['firstTextureAfterStartMs'] =
        (activation['providedUptimeMs'] as num) - (row['startUptimeMs'] as num);
    final video = t.widget<VideoPlayer>(find.byType(VideoPlayer)).controller;
    final start = (await video.position)!.inMilliseconds;
    final frames = <Map<String, Object?>>[];
    row['frames'] = frames;
    final offsets = video.value.duration.inMilliseconds > 6000
        ? [350, 950, 2950, 4950]
        : [80, 450];
    for (final offset in offsets) {
      var position = (await video.position)!.inMilliseconds;
      final watch = Stopwatch()..start();
      while (position - start < offset && watch.elapsedMilliseconds < 8000) {
        await tick(t);
        position = (await video.position)!.inMilliseconds;
      }
      expect(position - start, greaterThanOrEqualTo(offset));
      final request = BrightonFrameRequest(
        ticket: ++ticket,
        resourceDigest: digest,
        sessionId: 35,
        generation: 1,
        operationId: ticket,
        surfaceGeneration: 1,
        target: Duration(milliseconds: position + 160),
      );
      final result = Completer<BrightonOutputFrame>();
      final output = BrightonAVFrameSource();
      final subscription = output.watch(video).listen((f) {
        if (!result.isCompleted && request.accepts(f)) result.complete(f);
      });
      try {
        expect(await output.arm(video, request), true);
        await until(t, () => result.isCompleted);
        final frame = (await result.future).toJson();
        expect(frame['evidence'], 'texture_buffer_provided');
        frames.add(frame);
      } finally {
        await subscription.cancel();
        await output.disarm(video, request.ticket);
      }
    }
    expect(
      (frames.last['ptsMs'] as num) - (frames.first['ptsMs'] as num),
      greaterThan(200),
    );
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
    if (row['scenario'] == 'sdk_cold') {
      final ranges = native['activeRanges'] as Map;
      final transport = ranges['transportRecords'] as List;
      expect(transport, isNotEmpty);
      expect(transport.length, lessThanOrEqualTo(64));
      expect(
        transport.whereType<Map>().any((r) {
          final cdn = r['cdnResponse'];
          return r['startedEpochMs'] is num &&
              r['responseEpochMs'] is num &&
              cdn is Map &&
              cdn['qnmCache'] is String &&
              cdn['qiniuRequestId'] is String;
        }),
        true,
      );
      expect(
        transport.whereType<Map>().any(
          (r) => (r['transactions'] as List).isNotEmpty,
        ),
        true,
      );
      expect(
        transport.whereType<Map>().any(
          (r) =>
              r['startOffset'] == 0 &&
              r['firstBodyUptimeMs'] is num &&
              (r['firstBodyUptimeMs'] as num) <=
                  (activation['providedUptimeMs'] as num),
        ),
        true,
      );
    }
    row.addAll({
      'active': active,
      'ranges': native['activeRanges'],
      'nativeEvents': native['events'],
      'playerCount': players.length,
      'passed': true,
    });
  }

  void publish(Map<String, Object?> row) =>
      debugPrintSynchronously('BRIGHTON_CDN_ROW=${jsonEncode(row)}');

  for (
    var lap = 1;
    lap <= const int.fromEnvironment('CDN_COLD_ROUNDS', defaultValue: 2);
    lap++
  ) {
    for (var index = 0; index < samples.length; index++) {
      const filter = String.fromEnvironment('CDN_ONLY_SOURCES');
      if (filter.isNotEmpty && !filter.split(',').contains('${index + 1}')) {
        continue;
      }
      testWidgets('SDK cold CDN ${index + 1} round $lap', (t) async {
        final sample = fresh(samples[index], 'cold-$lap');
        final playback = BrightonIOSFeedPlayback();
        final media = BrightonFeedMedia(
          source: sample.toDemoSource(),
          contentLength: sample.contentLength!,
        );
        final lease = await BrightonIOSRangeCache().register(
          media.source,
          contentLength: media.contentLength,
          selectedStartup: true,
        );
        final row = <String, Object?>{
          'scenario': 'sdk_cold',
          'source': index + 1,
          'round': lap,
          'passed': false,
        };
        try {
          row['cachedBeforeBytes'] = (await lease.stats()).cachedBytes;
          expect(row['cachedBeforeBytes'], 0);
          await playback.open();
          await t.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: AnimatedBuilder(
                  animation: playback,
                  builder: (context, _) => playback.buildVideo(context),
                ),
              ),
            ),
          );
          expect(
            t.view.physicalSize.height,
            greaterThan(t.view.physicalSize.width),
          );
          row['startUptimeMs'] = _uptime();
          var done = false;
          Object? failure;
          bool? selected;
          unawaited(
            playback
                .select(sample.id, media)
                .then(
                  (v) {
                    selected = v;
                    done = true;
                  },
                  onError: (Object e) {
                    failure = e;
                    done = true;
                  },
                ),
          );
          await until(t, () => done);
          row['selectionElapsedMs'] = _uptime() - (row['startUptimeMs'] as num);
          row['selectionFailureType'] = failure?.runtimeType.toString();
          expect(failure, isNull);
          expect(selected, true);
          await observe(t, playback, sample, row);
        } finally {
          if (row['passed'] != true) {
            try {
              await playback.snapshot(includeRanges: true);
              row['failureDiagnostics'] = playback.diagnostics;
              row['failureRanges'] = (await lease.stats()).toJson();
            } catch (e) {
              row['diagnosticFailure'] = e.runtimeType.toString();
            }
          }
          publish(row);
          await playback.close();
          await lease.release();
          playback.dispose();
          await t.pumpWidget(const SizedBox());
        }
      });
    }
  }

  for (final gap
      in const bool.fromEnvironment('CDN_SKIP_FEED') ? <int>[] : [100, 250]) {
    testWidgets('CDN portrait burst and tail return, $gap ms gap', (t) async {
      final list = [for (final s in samples) fresh(s, 'feed-$gap')];
      final observed = <BrightonIOSRangeLease>[];
      try {
        for (final sample in list) {
          observed.add(
            await BrightonIOSRangeCache().register(
              sample.toDemoSource(),
              contentLength: sample.contentLength!,
            ),
          );
        }
        await t.pumpWidget(MaterialApp(home: IOSFeedDemoPage(samples: list)));
        await until(t, () => demoReady(t));
        final feed = demoFeed(t)!;
        final playback = feed.playback as BrightonIOSFeedPlayback;
        final pager = find.byKey(const ValueKey('brighton-feed-pages'));
        final pages = t.widget<PageView>(pager).controller!;
        final height = t.getSize(pager).height;
        Future<void> drag(int direction) async {
          final gesture = await t.startGesture(t.getCenter(pager));
          await gesture.moveBy(Offset(0, -direction * height * .25));
          await t.pump(const Duration(milliseconds: 16));
          await gesture.moveBy(Offset(0, -direction * height * .55));
          await gesture.up();
        }

        Future<void> stop(int index, String scenario) async {
          final from = pages.page!.round();
          final direction = (index - from).sign;
          final row = <String, Object?>{
            'scenario': scenario,
            'gapMs': gap,
            'source': index + 1,
            'passed': false,
          };
          final targets = <int>[];
          try {
            for (var step = 0; step < (index - from).abs(); step++) {
              if (step > 0) {
                await t.pump();
                await Future<void>.delayed(Duration(milliseconds: gap));
                await t.pump();
              }
              if (step == (index - from).abs() - 1) {
                row['cachedBeforeLastDrag'] =
                    (await observed[index].stats()).cachedBytes;
                row['readyBeforeLastDrag'] = playback.isReady(
                  feed.mediaBuilder(list[index]),
                );
                row['switchingBeforeLastDrag'] = feed.switching;
                row['preloadDataBeforeLastDrag'] =
                    feed.diagnostics['dataPreload'];
                final digest = feed.mediaBuilder(list[index]).source.key.digest;
                row['targetHistoryBeforeLastDrag'] =
                    (playback.diagnostics['events'] as List)
                        .whereType<Map>()
                        .where((event) => event['resourceDigest'] == digest)
                        .toList();
              }
              await drag(direction);
              targets.add(pages.page!.round());
            }
            row['gesturePages'] = targets;
            row['startUptimeMs'] = _uptime();
            expect(targets, [
              for (
                var i = from + direction;
                i != index + direction;
                i += direction
              )
                i,
            ]);
            await until(t, () => feed.index == index && demoReady(t));
            await observe(t, playback, list[index], row);
            expect(feed.playbackError, isNull);
          } finally {
            if (row['passed'] != true) {
              try {
                await playback.snapshot(includeRanges: true);
                row['failureDiagnostics'] = playback.diagnostics;
                row['failureRanges'] = (await observed[index].stats()).toJson();
              } catch (e) {
                row['diagnosticFailure'] = e.runtimeType.toString();
              }
            }
            publish(row);
          }
        }

        try {
          await stop(4, 'forward_burst');
          await drag(1);
          await until(t, () => feed.tailChecked && !feed.loadingMore);
          expect(feed.index, 4);
          await stop(3, 'tail_return');
          await stop(0, 'reverse_burst');
          await until(t, () => playback.isReady(feed.mediaBuilder(list[1])));
          await stop(1, 'prepared_control');
        } finally {
          await feed.close();
          await t.pumpWidget(const SizedBox());
        }
      } finally {
        await demoFeed(t)?.close();
        await t.pumpWidget(const SizedBox());
        for (final lease in observed) {
          await lease.release();
        }
      }
    });
  }
}
