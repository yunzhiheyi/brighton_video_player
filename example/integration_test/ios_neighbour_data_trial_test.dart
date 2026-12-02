import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'package:brighton_native_avfoundation/feed_playback.dart';
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_native_avfoundation/range_cache.dart';
import 'package:brighton_video_player/brighton_feed.dart';
import 'package:brighton_video_player/brighton_video_player.dart'
    show BrightonFrameRequest, BrightonOutputFrame;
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
var _ticket = 45000;

class _ObservedPlayback extends BrightonIOSFeedPlayback {
  final dataCalls = <Map<String, Object?>>[];
  final warmCalls = <Map<String, Object?>>[];

  @override
  Future<bool> prefetchData(
    BrightonFeedMedia media,
    Future<void> cancelled,
  ) async {
    final row = <String, Object?>{
      'resourceDigest': media.source.key.digest,
      'startedUptimeMs': _uptime(),
    };
    dataCalls.add(row);
    try {
      final result = await super.prefetchData(media, cancelled);
      row['completed'] = result;
      return result;
    } finally {
      row['finishedUptimeMs'] = _uptime();
    }
  }

  @override
  Future<void> warm(BrightonFeedMedia media) async {
    final row = <String, Object?>{
      'resourceDigest': media.source.key.digest,
      'startedUptimeMs': _uptime(),
    };
    warmCalls.add(row);
    try {
      await super.warm(media);
    } finally {
      row['finishedUptimeMs'] = _uptime();
    }
  }
}

Future<void> _tick(WidgetTester t) async {
  await t.pump();
  await Future<void>.delayed(const Duration(milliseconds: 15));
}

Future<void> _until(WidgetTester t, bool Function() ready) async {
  final watch = Stopwatch()..start();
  while (!ready() && watch.elapsedMilliseconds < 25000) {
    await _tick(t);
  }
  expect(ready(), true);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final decoded = decodeVideoSamples(
    const String.fromEnvironment('VIDEO_SAMPLES'),
  );
  if (decoded.any((s) => Uri.parse(s.url).host != '127.0.0.1')) {
    throw ArgumentError('This controlled trial requires loopback fixtures');
  }
  const rotate = int.fromEnvironment('TRIAL_ROTATE');
  final sources = [
    for (var i = 0; i < decoded.length; i++)
      decoded[(i + rotate) % decoded.length],
  ];
  const filter = String.fromEnvironment('TRIAL_SCENARIOS');
  const label = String.fromEnvironment('TRIAL_LABEL', defaultValue: 'a1');
  const mode = String.fromEnvironment(
    'SUPPLY_MODE',
    defaultValue: 'window_headers',
  );
  final run = DateTime.now().microsecondsSinceEpoch;
  for (final scenario in ['next300', 'next900', 'burst100', 'burst250']) {
    if (filter.isNotEmpty && !filter.split(',').contains(scenario)) continue;
    testWidgets('neighbour data trial $label $scenario', (t) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      final samples = [
        for (var i = 0; i < sources.length; i++)
          VideoSample(
            id: '$run-$label-$scenario-$i',
            title: sources[i].title,
            url: Uri.parse(sources[i].url)
                .replace(
                  queryParameters: {
                    'mode': mode,
                    'trace': '1',
                    'trace_chunks': '1',
                    'tag': '$label-$scenario-$i-$run',
                  },
                )
                .toString(),
            contentLength: sources[i].contentLength,
            etag: sources[i].etag,
          ),
      ];
      final playback = _ObservedPlayback();
      final leases = <BrightonIOSRangeLease>[];
      var requests = 0;
      final feed = BrightonFeedController<VideoSample>(
        playback: playback,
        itemId: (s) => s.id,
        mediaBuilder: (s) => BrightonFeedMedia(
          source: s.toDemoSource(),
          contentLength: s.contentLength!,
        ),
        loadPage: (request) async => BrightonFeedPage(
          items: ++requests == 1 ? samples : <VideoSample>[],
          hasMore: false,
          nextCursor: 5,
        ),
      );
      bool ready() =>
          !feed.switching &&
          feed.currentItem != null &&
          feed.playbackError == null &&
          playback.activeItemId == feed.currentItem!.id &&
          playback.displayedItemId == feed.currentItem!.id;
      final row = <String, Object?>{
        'label': label,
        'scenario': scenario,
        'mode': mode,
        'measurementRevision': 2,
        'rotation': rotate,
        'sourceOrder': sources.map((s) => s.id).toList(),
        'run': run,
        'passed': false,
        'stops': <Map<String, Object?>>[],
      };
      final stops = row['stops']! as List<Map<String, Object?>>;
      final pager = find.byKey(const ValueKey('brighton-feed-pages'));
      Future<void> dwell(int milliseconds) async {
        final watch = Stopwatch()..start();
        while (watch.elapsedMilliseconds < milliseconds) {
          await _tick(t);
        }
      }

      Future<void> drag(int direction) async {
        final height = t.getSize(pager).height;
        final gesture = await t.startGesture(t.getCenter(pager));
        await gesture.moveBy(Offset(0, -direction * height * .25));
        await t.pump(const Duration(milliseconds: 16));
        await gesture.moveBy(Offset(0, -direction * height * .55));
        await gesture.up();
      }

      Future<void> stop(int target, String name, {int gap = 100}) async {
        final pages = t.widget<PageView>(pager).controller!;
        final from = pages.page!.round();
        final direction = (target - from).sign;
        final stop = <String, Object?>{'target': target, 'name': name};
        stops.add(stop);
        for (var step = 0; step < (target - from).abs(); step++) {
          if (step > 0) await dwell(gap);
          if (step == (target - from).abs() - 1) {
            // Do not delay the timed gesture with an asynchronous disk query.
            stop['cacheBeforeDragEvidence'] = 'not_sampled_to_preserve_dwell';
            stop['readyBeforeLastDrag'] = playback.isReady(
              feed.mediaBuilder(samples[target]),
            );
            stop['targetDataCallsBeforeLastDrag'] = playback.dataCalls
                .where(
                  (r) =>
                      r['resourceDigest'] ==
                      samples[target].toDemoSource().key.digest,
                )
                .toList();
            stop['beforeLastDragUptimeMs'] = _uptime();
          }
          await drag(direction);
        }
        stop['startUptimeMs'] = _uptime();
        await _until(t, () => feed.index == target && ready());
        final video = t
            .widget<VideoPlayer>(find.byType(VideoPlayer))
            .controller;
        final origin = (await video.position)!.inMilliseconds;
        final frames = <Map<String, Object?>>[];
        for (final offset in [350, 950]) {
          var position = (await video.position)!.inMilliseconds;
          final watch = Stopwatch()..start();
          while (position - origin < offset &&
              watch.elapsedMilliseconds < 8000) {
            await _tick(t);
            position = (await video.position)!.inMilliseconds;
          }
          expect(position - origin, greaterThanOrEqualTo(offset));
          final request = BrightonFrameRequest(
            ticket: ++_ticket,
            resourceDigest: samples[target].toDemoSource().key.digest,
            sessionId: 45,
            generation: 1,
            operationId: _ticket,
            surfaceGeneration: 1,
            target: Duration(milliseconds: position + 160),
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
            await _until(t, () => result.isCompleted);
            frames.add((await result.future).toJson());
          } finally {
            await subscription.cancel();
            await output.disarm(video, request.ticket);
          }
        }
        expect(
          (frames.last['ptsMs'] as num) - (frames.first['ptsMs'] as num),
          greaterThan(350),
        );
        await playback.snapshot(includeRanges: true);
        final native = playback.diagnostics['native'] as Map;
        final players = (native['players'] as List).cast<Map>();
        expect(players.length, lessThanOrEqualTo(3));
        expect(native['audioOwnerPlayerId'], native['activePlayerId']);
        for (final p in players.where(
          (p) => p['playerId'] != native['activePlayerId'],
        )) {
          expect(p['muted'], true);
          expect(p['rate'], 0);
        }
        final activation = (playback.diagnostics['events'] as List)
            .whereType<Map>()
            .lastWhere(
              (e) =>
                  e['type'] == 'activation' &&
                  e['resourceDigest'] ==
                      samples[target].toDemoSource().key.digest,
            );
        stop.addAll({
          'firstTextureMs':
              (activation['providedUptimeMs'] as num) -
              (stop['startUptimeMs'] as num),
          'activation': activation,
          'native': native,
          'frames': frames,
          'passed': true,
        });
      }

      try {
        for (final sample in samples) {
          leases.add(
            await BrightonIOSRangeCache().register(
              sample.toDemoSource(),
              contentLength: sample.contentLength!,
            ),
          );
          expect((await leases.last.stats()).cachedBytes, 0);
        }
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonFeedView<VideoSample>(
                controller: feed,
                overlayBuilder: (context, item, index) => const SizedBox(),
              ),
            ),
          ),
        );
        await _until(t, ready);
        row['initialReadyUptimeMs'] = _uptime();
        await dwell(scenario == 'next300' ? 300 : 900);
        if (scenario.startsWith('next')) {
          await stop(1, 'adjacent');
        } else {
          final gap = scenario == 'burst100' ? 100 : 250;
          await stop(4, 'forward', gap: gap);
          await drag(1);
          await _until(t, () => feed.tailChecked && !feed.loadingMore);
          row['tailQueryCount'] = requests - 1;
          await stop(3, 'tail_return', gap: gap);
          await stop(0, 'reverse', gap: gap);
          await _until(
            t,
            () => playback.isReady(feed.mediaBuilder(samples[1])),
          );
          await stop(1, 'prepared_control', gap: gap);
        }
        row['passed'] = true;
      } finally {
        row['dataCalls'] = playback.dataCalls;
        row['warmCalls'] = playback.warmCalls;
        row['diagnostics'] = feed.diagnostics;
        await feed.close();
        await t.pumpWidget(const SizedBox());
        feed.dispose();
        for (final lease in leases) {
          await lease.release();
        }
        row['closed'] = true;
        debugPrintSynchronously('BRIGHTON_NEIGHBOUR_ROW=${jsonEncode(row)}');
      }
    });
  }
}
