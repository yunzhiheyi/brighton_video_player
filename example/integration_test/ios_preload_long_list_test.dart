import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:math' as math;

import 'package:brighton_native_avfoundation/feed_playback.dart';
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_native_avfoundation/range_cache.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';

final _clock = DynamicLibrary.process()
    .lookupFunction<Uint64 Function(Int32), int Function(int)>(
      'clock_gettime_nsec_np',
    );
double _uptime() => _clock(8) / 1e6;
var _ticket = 43000;

Future<void> _tick(WidgetTester t) async {
  await t.pump();
  await Future<void>.delayed(const Duration(milliseconds: 15));
}

Future<void> _until(
  WidgetTester t,
  bool Function() ready, {
  int timeout = 25000,
}) async {
  final watch = Stopwatch()..start();
  while (!ready() && watch.elapsedMilliseconds < timeout) {
    await _tick(t);
  }
  expect(ready(), true);
}

Future<T> _drive<T>(WidgetTester t, Future<T> work) async {
  var done = false;
  final handled = work.whenComplete(() => done = true);
  handled.ignore();
  await _until(t, () => done);
  return handled;
}

Future<void> _observe(
  WidgetTester t,
  BrightonFeedController<int> feed,
  BrightonIOSFeedPlayback playback,
  int index,
  Map<String, Object?> row,
) async {
  expect(feed.index, index);
  expect(feed.playbackError, isNull);
  final media = feed.mediaBuilder(index);
  final video = t.widget<VideoPlayer>(find.byType(VideoPlayer)).controller;
  final origin = (await video.position)!.inMilliseconds;
  final frames = <Map<String, Object?>>[];
  row['frames'] = frames;
  for (final offset in [350, 950]) {
    var position = (await video.position)!.inMilliseconds;
    final watch = Stopwatch()..start();
    while (position - origin < offset && watch.elapsedMilliseconds < 8000) {
      await _tick(t);
      position = (await video.position)!.inMilliseconds;
    }
    expect(position - origin, greaterThanOrEqualTo(offset));
    final request = BrightonFrameRequest(
      ticket: ++_ticket,
      resourceDigest: media.source.key.digest,
      sessionId: 43,
      generation: 1,
      operationId: _ticket,
      surfaceGeneration: 1,
      target: Duration(milliseconds: position + 160),
    );
    final output = BrightonAVFrameSource(),
        result = Completer<BrightonOutputFrame>();
    final sub = output.watch(video).listen((frame) {
      if (!result.isCompleted && request.accepts(frame)) {
        result.complete(frame);
      }
    });
    try {
      expect(await output.arm(video, request), true);
      await _until(t, () => result.isCompleted, timeout: 5000);
      frames.add((await result.future).toJson());
    } finally {
      await sub.cancel();
      await output.disarm(video, request.ticket);
    }
  }
  expect(
    (frames.last['ptsMs'] as num) - (frames.first['ptsMs'] as num),
    greaterThan(350),
  );
  await playback.snapshot(includeRanges: true);
  final state = playback.diagnostics['native'] as Map;
  final players = (state['players'] as List).cast<Map>();
  expect(players.length, lessThanOrEqualTo(3));
  expect(state['audioOwnerPlayerId'], state['activePlayerId']);
  for (final player in players.where(
    (p) => p['playerId'] != state['activePlayerId'],
  )) {
    expect(player['muted'], true);
    expect(player['rate'], 0);
  }
  final activation = (playback.diagnostics['events'] as List)
      .whereType<Map>()
      .lastWhere(
        (e) =>
            e['type'] == 'activation' &&
            e['resourceDigest'] == media.source.key.digest,
      );
  row.addAll({
    'activation': activation,
    'native': state,
    'dataPreload': feed.diagnostics['dataPreload'],
    'passed': true,
  });
  if (row['startUptimeMs'] is num) {
    row['firstTextureMs'] =
        (activation['providedUptimeMs'] as num) - (row['startUptimeMs'] as num);
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const runCase = String.fromEnvironment(
    'PRELOAD_CASE',
    defaultValue: 'resume',
  );
  final run = DateTime.now().microsecondsSinceEpoch;
  if (runCase == 'resume' || runCase == 'both') {
    testWidgets(
      'cancelled same-item selection cannot keep neighbour preload blocked after resume',
      (t) async {
        await SystemChrome.setPreferredOrientations([
          DeviceOrientation.portraitUp,
        ]);
        const base = String.fromEnvironment('FAULT_BASE'),
            etag = String.fromEnvironment('FAULT_ETAG');
        const length = int.fromEnvironment('FAULT_LENGTH');
        const expectedReady = bool.fromEnvironment('EXPECT_PRELOAD_RESUMED');
        final playback = BrightonIOSFeedPlayback();
        final feed = BrightonFeedController<int>(
          playback: playback,
          itemId: (i) => '$run-$i',
          mediaBuilder: (i) => BrightonFeedMedia(
            source: MediaSource(
              key: ResourceKey(
                tenant: 'preload43',
                permissionScope: 'fixture',
                contentId: '$run-$i',
                assetVersion: 'v1',
              ),
              uri: Uri.parse('$base/video.mp4?tag=$run-$i&mode=good'),
              expectedETag: etag,
            ),
            contentLength: length,
          ),
          loadPage: (_) async =>
              const BrightonFeedPage(items: [0, 1], hasMore: false),
        );
        final report = <String, Object?>{
          'scenario': 'cancelled_same_item_resume',
          'expectedReady': expectedReady,
          'passed': false,
        };
        try {
          await t.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: BrightonFeedView<int>(
                  controller: feed,
                  overlayBuilder: (_, item, _) => const SizedBox(),
                ),
              ),
            ),
          );
          await _until(
            t,
            () => !feed.switching && playback.activeItemId == '$run-0',
          );
          final selected = feed.select(0, force: true);
          await _drive(t, feed.setPlaying(false));
          await _drive(t, selected);
          expect(playback.activeItemId, '$run-0');
          expect(playback.isReady(feed.mediaBuilder(1)), false);
          await _drive(t, feed.setPlaying(true));
          final watch = Stopwatch()..start();
          while (!playback.isReady(feed.mediaBuilder(1)) &&
              watch.elapsedMilliseconds < 4000) {
            await _tick(t);
          }
          report['readyAfterResume'] = playback.isReady(feed.mediaBuilder(1));
          report['readinessObservedAfterMs'] = watch.elapsedMilliseconds;
          await playback.snapshot(includeRanges: true);
          report['beforeDrag'] = feed.diagnostics;
          expect(report['readyAfterResume'], expectedReady);
          expect(feed.playbackError, isNull);
          expect(playback.playingIntent, true);
          report['startUptimeMs'] = _uptime();
          final pager = find.byKey(const ValueKey('brighton-feed-pages'));
          await t.drag(pager, Offset(0, -t.getSize(pager).height * .8));
          await _until(
            t,
            () => !feed.switching && playback.activeItemId == '$run-1',
          );
          await _observe(t, feed, playback, 1, report);
        } finally {
          if (report['passed'] != true) {
            await playback.snapshot(includeRanges: true);
            report['failureDiagnostics'] = feed.diagnostics;
          }
          debugPrintSynchronously(
            'BRIGHTON_PRELOAD43_ROW=${jsonEncode(report)}',
          );
          await feed.close();
          feed.dispose();
          playback.dispose();
          await t.pumpWidget(const SizedBox());
        }
      },
    );
  }
  if (runCase == 'long' || runCase == 'both') {
    testWidgets(
      'ninety-six identities paginate, exceed cache windows, and replay on reverse swipes',
      (t) async {
        await SystemChrome.setPreferredOrientations([
          DeviceOrientation.portraitUp,
        ]);
        final samples = decodeVideoSamples(
          const String.fromEnvironment('VIDEO_SAMPLES'),
        );
        expect(samples.length, 5);
        final playback = BrightonIOSFeedPlayback();
        final pageRequests = <Map<String, Object?>>[];
        final feed = BrightonFeedController<int>(
          playback: playback,
          itemId: (i) => '$run-$i',
          mediaBuilder: (i) => BrightonFeedMedia(
            source: MediaSource(
              key: ResourceKey(
                tenant: 'long43',
                permissionScope: 'fixture',
                contentId: '$run-$i',
                assetVersion: 'v1',
              ),
              uri: Uri.parse(
                samples[i % 5].url,
              ).replace(queryParameters: {'tag': 'long43-$run-$i'}),
              expectedETag: samples[i % 5].etag,
            ),
            contentLength: samples[i % 5].contentLength!,
          ),
          loadPage: (request) async {
            final start = request.isRefresh ? 0 : request.cursor as int;
            final end = math.min(start + 5, 96);
            pageRequests.add({
              'cursor': request.cursor,
              'refresh': request.isRefresh,
              'tailCheck': request.isTailCheck,
            });
            return BrightonFeedPage(
              items: List.generate(end - start, (i) => start + i),
              hasMore: end < 96,
              nextCursor: end,
            );
          },
        );
        final report = <String, Object?>{
          'scenario': '96_identity_forward_reverse',
          'passed': false,
          'physicalDeviceAcceptance': false,
        };
        final stops = <Map<String, Object?>>[];
        final started = Stopwatch()..start();
        final pager = find.byKey(const ValueKey('brighton-feed-pages'));
        Future<void> drag(int direction) async {
          final gesture = await t.startGesture(t.getCenter(pager));
          final height = t.getSize(pager).height;
          await gesture.moveBy(Offset(0, -direction * height * .25));
          await t.pump(const Duration(milliseconds: 16));
          await gesture.moveBy(Offset(0, -direction * height * .55));
          await gesture.up();
        }

        Future<void> stop(
          int index,
          String scenario, {
          bool move = true,
        }) async {
          final media = feed.mediaBuilder(index);
          final lease = await BrightonIOSRangeCache().register(
            media.source,
            contentLength: media.contentLength,
          );
          final cached = await lease.stats();
          await lease.release();
          final row = <String, Object?>{
            'scenario': scenario,
            'index': index,
            'passed': false,
            'cachedBeforeDrag': cached.cachedBytes,
            'readyBeforeDrag': playback.isReady(media),
            'startUptimeMs': _uptime(),
          };
          if (!move) row.remove('startUptimeMs');
          try {
            if (move) {
              await drag(index > feed.index ? 1 : -1);
            }
            await _until(
              t,
              () =>
                  feed.index == index &&
                  !feed.switching &&
                  playback.activeItemId == '$run-$index',
            );
            await _observe(t, feed, playback, index, row);
          } finally {
            stops.add(row);
            debugPrintSynchronously('BRIGHTON_LONG43_ROW=${jsonEncode(row)}');
          }
        }

        try {
          await t.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: BrightonFeedView<int>(
                  controller: feed,
                  overlayBuilder: (_, item, _) => const SizedBox(),
                ),
              ),
            ),
          );
          await _until(
            t,
            () => !feed.switching && playback.activeItemId == '$run-0',
          );
          await stop(0, 'forward', move: false);
          for (var index = 1; index < 96; index++) {
            await stop(index, 'forward');
          }
          await drag(1);
          await _until(t, () => feed.tailChecked && !feed.loadingMore);
          expect(feed.index, 95);
          final checkpoints = {94, 80, 64, 48, 32, 16, 0};
          for (var index = 94; index >= 0; index--) {
            if (checkpoints.contains(index)) {
              await stop(index, 'reverse');
            } else {
              await drag(-1);
              await _tick(t);
              await Future<void>.delayed(const Duration(milliseconds: 100));
            }
          }
          expect(feed.playbackError, isNull);
          expect(feed.items.length, 96);
          report.addAll({
            'passed': true,
            'elapsedMs': started.elapsedMilliseconds,
            'stops': stops.length,
            'pageRequests': pageRequests,
            'lastDiagnostics': feed.diagnostics,
          });
        } finally {
          if (report['passed'] != true) {
            await playback.snapshot(includeRanges: true);
            report['failureDiagnostics'] = feed.diagnostics;
          }
          try {
            await feed.close();
            report['closeCompleted'] = true;
          } finally {
            debugPrintSynchronously(
              'BRIGHTON_LONG43_SUMMARY=${jsonEncode(report)}',
            );
            feed.dispose();
            playback.dispose();
            await t.pumpWidget(const SizedBox());
          }
        }
      },
    );
  }
}
