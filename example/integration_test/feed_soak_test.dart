import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:brighton_native_android/feed_playback.dart';
import 'package:brighton_native_android/frame_source.dart';
import 'package:brighton_native_avfoundation/feed_playback.dart';
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_example/native_feed_demo_page.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';

import 'feed_demo_probe.dart';

/// Test-only host and probes. No core strategy or ordinary demo configuration.
class _Host {
  _Host(this.t, this.samples, this.label, {this.total = 48});
  final WidgetTester t;
  final List<VideoSample> samples;
  final String label;
  final int total;
  final observer = RouteObserver<PageRoute<dynamic>>();
  final oldPlayers = <int, String>{};
  final rows = <Map<String, Object?>>[];
  final output = Platform.isIOS
      ? BrightonAVFrameSource() as BrightonFrameSource
      : BrightonAndroidFrameSource();
  late BrightonFeedPlayback playback;
  var route = 0, gestures = 0, ticket = 47000;
  int maxPlayers = 0;
  final run = DateTime.now().microsecondsSinceEpoch;
  final pager = find.byKey(const ValueKey('brighton-feed-pages'));
  BrightonFeedController<VideoSample> get feed => demoFeed(t)!;
  VideoPlayerController get player =>
      t.widget<VideoPlayer>(find.byType(VideoPlayer)).controller;

  Future<void> tick() async {
    await t.pump();
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }

  Future<void> wait(int ms) async {
    final w = Stopwatch()..start();
    while (w.elapsedMilliseconds < ms) {
      await tick();
    }
  }

  Future<void> until(bool Function() done, {int ms = 25000}) async {
    final w = Stopwatch()..start();
    while (!done() && w.elapsedMilliseconds < ms) {
      await tick();
    }
    expect(
      done(),
      true,
      reason: '$label timed out after ${w.elapsedMilliseconds}ms',
    );
  }

  Future<T> drive<T>(Future<T> work) async {
    var done = false;
    final handled = work.whenComplete(() => done = true);
    handled.ignore();
    await until(() => done);
    return handled;
  }

  Future<void> mount() async {
    await t.pumpWidget(
      MaterialApp(
        navigatorObservers: [observer],
        theme: ThemeData.dark(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              key: const ValueKey('soak-open'),
              onPressed: () {
                route++;
                playback = Platform.isIOS
                    ? BrightonIOSFeedPlayback()
                    : BrightonAndroidFeedPlayback();
                unawaited(
                  Navigator.of(context).push(
                    MaterialPageRoute<bool>(
                      builder: (_) => NativeFeedDemoPage(
                        samples: samples,
                        playback: playback,
                        snapshot: snapshot,
                        disableL3: () async {},
                        routeObserver: observer,
                        loadPage: (request) async {
                          final start = request.isRefresh
                              ? 0
                              : request.cursor as int;
                          final end = math.min(start + 5, total);
                          return BrightonFeedPage(
                            items: [
                              for (var i = start; i < end; i++)
                                VideoSample(
                                  id: 'soak47-$run-$route-$i',
                                  title:
                                      '${samples[i % samples.length].title} · ${i + 1}',
                                  url: samples[i % samples.length].url,
                                  contentLength:
                                      samples[i % samples.length].contentLength,
                                  etag: samples[i % samples.length].etag,
                                ),
                            ],
                            hasMore: end < total,
                            nextCursor: end,
                          );
                        },
                      ),
                    ),
                  ),
                );
              },
              child: const Text('Open Feed'),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> push() async {
    await t.tap(find.byKey(const ValueKey('soak-open')));
    await until(() => demoFeed(t) != null);
  }

  Future<void> ready() async {
    await until(() => demoReady(t) || feed.playbackError != null);
    expect(feed.playbackError, isNull);
    final pages = t.widget<PageView>(pager).controller!;
    await until(() => !pages.position.isScrollingNotifier.value);
    await t.pump();
    expect(feed.playbackError, isNull);
  }

  Future<void> drag(int direction, {int gap = 100}) async {
    final g = await t.startGesture(t.getCenter(pager));
    final h = t.getSize(pager).height;
    await g.moveBy(Offset(0, -direction * h * .25));
    await t.pump(const Duration(milliseconds: 16));
    await g.moveBy(Offset(0, -direction * h * .55));
    await g.up();
    gestures++;
    await wait(gap);
  }

  Future<void> snapshot() async {
    if (playback is BrightonIOSFeedPlayback) {
      await (playback as BrightonIOSFeedPlayback).snapshot();
    } else {
      await (playback as BrightonAndroidFeedPlayback).snapshot();
    }
  }

  BrightonFrameRequest request(String digest, Duration target) =>
      BrightonFrameRequest(
        ticket: ++ticket,
        resourceDigest: digest,
        sessionId: 47,
        generation: 1,
        operationId: ticket,
        surfaceGeneration: 1,
        target: target,
      );

  Future<bool> rawArm(int id, String digest) async =>
      await MethodChannel(
        Platform.isIOS
            ? 'brighton.dev/frame_evidence'
            : 'brighton.dev/android_frame_evidence',
      ).invokeMethod<bool>('arm', {
        'playerId': id,
        ...request(digest, Duration.zero).toJson(),
      }) ??
      false;

  Future<void> collect() async {
    await snapshot();
    final native = playback.diagnostics['native'] as Map;
    final players = native['players'] as List;
    maxPlayers = math.max(maxPlayers, players.length);
    expect(players.length, lessThanOrEqualTo(3));
    for (final p in players.cast<Map>()) {
      oldPlayers[p['playerId'] as int] = p['resourceDigest'] as String;
      if (p['playerId'] != native['activePlayerId']) {
        if (Platform.isIOS) {
          expect(p['muted'], true);
          expect(p['rate'], 0);
        } else {
          expect(p['volume'], 0);
          expect(p['playWhenReady'], false);
        }
      }
    }
    if (demoReady(t) && playback.playingIntent) {
      expect(native['audioOwnerPlayerId'], native['activePlayerId']);
    }
  }

  Future<Map<String, Object?>> observe(String phase) async {
    await ready();
    final v = player;
    final origin = (await v.position)!;
    await until(
      () =>
          playback.progress.value.position >=
          origin + const Duration(milliseconds: 500),
      ms: 12000,
    );
    final frames = <Map<String, Object?>>[];
    for (var i = 0; i < 2; i++) {
      final position = (await v.position)!;
      final r = request(
        feed.mediaBuilder(feed.currentItem!).source.key.digest,
        position + const Duration(milliseconds: 100),
      );
      final result = Completer<BrightonOutputFrame>();
      final sub = output.watch(v).listen((f) {
        if (!result.isCompleted && r.accepts(f)) result.complete(f);
      });
      try {
        expect(await output.arm(v, r), true);
        await until(() => result.isCompleted, ms: 5000);
        frames.add((await result.future).toJson());
      } finally {
        await sub.cancel();
        await output.disarm(v, r.ticket);
      }
      if (i == 0) await wait(400);
    }
    expect(
      (frames.last['ptsMs'] as num) - (frames.first['ptsMs'] as num),
      greaterThan(200),
    );
    await collect();
    final row = <String, Object?>{
      'phase': phase,
      'index': feed.index,
      'gestures': gestures,
      'rssBytes': ProcessInfo.currentRss,
      'frames': frames,
      'pendingWorkCount': playback.diagnostics['pendingWorkCount'],
      'nativePlayers': (playback.diagnostics['native'] as Map)['players'],
    };
    rows.add(row);
    return row;
  }

  Future<Map<String, Object?>> close() async {
    await collect();
    final current = feed;
    final w = Stopwatch()..start();
    await t.tap(find.byIcon(Icons.arrow_back));
    await until(
      () => find.byKey(const ValueKey('soak-open')).evaluate().isNotEmpty,
    );
    final routeClosedMs = w.elapsedMilliseconds;
    await t.pumpAndSettle();
    expect(current.closed, true);
    expect(find.byType(VideoPlayer), findsNothing);
    var rejected = 0;
    for (final entry in oldPlayers.entries) {
      expect(await rawArm(entry.key, entry.value), false);
      rejected++;
    }
    await wait(750);
    return {
      'routeClosedObservedMs': routeClosedMs,
      'validationAndQuiescenceMs': w.elapsedMilliseconds,
      'oldNativeIdsRejected': rejected,
      'rssBytesAfterClose': ProcessInfo.currentRss,
    };
  }

  Future<void> cleanup() async {
    final current = demoFeed(t);
    if (current != null) await drive(current.close());
    await t.pumpWidget(const SizedBox());
  }
}

class _Fault {
  final client = HttpClient();
  final base = const String.fromEnvironment('FAULT_BASE');
  Future<Map<String, dynamic>> call(
    String group,
    String path, [
    String? mode,
  ]) async {
    final uri = Uri.parse('$base/$path')
        .replace(queryParameters: {'group': group, 'mode': ?mode});
    final r = await (await client.getUrl(uri)).close();
    expect(r.statusCode, 200);
    return jsonDecode(await utf8.decoder.bind(r).join())
        as Map<String, dynamic>;
  }

  Future<void> control(String group, String mode) async {
    await call(group, '_control', mode);
  }

  Future<Map<String, dynamic>> stats(String group) => call(group, '_stats');
  List<VideoSample> samples(String group) =>
      decodeVideoSamples(const String.fromEnvironment('FAULT_SAMPLES'))
          .map(
            (s) => VideoSample(
              id: s.id,
              title: s.title,
              contentLength: s.contentLength,
              etag: s.etag,
              url: Uri.parse(s.url)
                  .replace(queryParameters: {'group': group})
                  .toString(),
            ),
          )
          .toList();
  Future<Map<String, dynamic>> waitFor(
    _Host h,
    String group,
    bool Function(Map) done,
  ) async {
    var state = await stats(group);
    final w = Stopwatch()..start();
    while (!done(state) && w.elapsedMilliseconds < 6000) {
      await h.wait(100);
      state = await stats(group);
    }
    expect(
      done(state),
      true,
      reason: 'Fault was not exercised / did not drain: $state',
    );
    return state;
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const mode = String.fromEnvironment('SOAK_CASE', defaultValue: 'all');
  const seconds = int.fromEnvironment('SOAK_SECONDS', defaultValue: 300);
  const loopback = bool.fromEnvironment('SOAK_LOOPBACK');
  if (mode == 'all' || mode == 'public') {
    testWidgets('public portrait continuous fast swipes and repeated release', (
      t,
    ) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      final h = _Host(
        t,
        decodeVideoSamples(
          loopback
              ? const String.fromEnvironment('FAULT_SAMPLES')
              : const String.fromEnvironment('VIDEO_SAMPLES'),
        ),
        loopback ? 'loopback' : 'public',
      );
      final report = <String, Object?>{
        'platform': Platform.operatingSystem,
        'scenario': loopback ? 'loopback_soak' : 'public_soak',
        'plannedSeconds': seconds,
        'passed': false,
        'physicalDeviceAcceptance': false,
        'metadataSource': 'local_callback_not_business_API',
        'rows': h.rows,
      };
      final closes = <Map<String, Object?>>[];
      final visits = <int>{};
      try {
        await h.mount();
        await h.push();
        await h.observe('initial');
        final w = Stopwatch()..start();
        var direction = 1;
        while (w.elapsed.inSeconds < seconds) {
          for (var i = 0; i < 24; i++) {
            if (h.feed.index >= 47) direction = -1;
            if (h.feed.index <= 0) direction = 1;
            visits.add(h.feed.index);
            await h.drag(direction);
          }
          final stop = Stopwatch()..start();
          await h.ready();
          final readyMs = stop.elapsedMilliseconds;
          final row = await h.observe('burst');
          row.addAll({
            'elapsedMs': w.elapsedMilliseconds,
            'stopToReadyObservedMs': readyMs,
          });
          debugPrintSynchronously(
            'BRIGHTON_SOAK_PROGRESS=${jsonEncode({'platform': Platform.operatingSystem, 'seconds': w.elapsed.inSeconds, 'gestures': h.gestures, 'stops': h.rows.length, 'rssBytes': row['rssBytes']})}',
          );
        }
        report['continuousElapsedMs'] = w.elapsedMilliseconds;
        report['distinctLogicalIndices'] = visits.length;
        expect(visits.length, greaterThanOrEqualTo(seconds >= 120 ? 40 : 3));
        closes.add(await h.close());
        for (var cycle = 0; cycle < 3; cycle++) {
          await h.push();
          await h.ready();
          for (var i = 0; i < 8; i++) {
            await h.drag(1);
          }
          await h.observe('reopen-$cycle');
          closes.add(await h.close());
        }
        expect(
          t.view.physicalSize.height,
          greaterThan(t.view.physicalSize.width),
        );
        report.addAll({
          'passed': true,
          'gestures': h.gestures,
          'closes': closes,
          'maxObservedNativePlayers': h.maxPlayers,
          'portrait': true,
        });
      } catch (e) {
        report['failureType'] = e.runtimeType.toString();
        if (demoFeed(t) != null) {
          await h.snapshot();
          report['diagnostics'] = h.feed.diagnostics;
        }
        rethrow;
      } finally {
        await h.cleanup();
        debugPrintSynchronously('BRIGHTON_SOAK_RESULT=${jsonEncode(report)}');
      }
    }, timeout: const Timeout(Duration(minutes: 15)));
  }

  if (mode == 'all' || mode == 'faults') {
    for (final kind in [
      'headers',
      'recover',
      'pause',
      'cancel_exit',
      'timeout_retry',
    ]) {
      testWidgets('controlled weak network $kind', (t) async {
        await SystemChrome.setPreferredOrientations([
          DeviceOrientation.portraitUp,
        ]);
        final f = _Fault(),
            group = 'weak47-${DateTime.now().microsecondsSinceEpoch}';
        var samples = f.samples(group);
        final targetGroup = '$group-target';
        if (kind == 'cancel_exit' || kind == 'timeout_retry') {
          final second = f.samples(targetGroup)[1];
          samples = [samples[0], second, samples[2]];
          await f.control(targetGroup, 'headers');
        }
        final h = _Host(t, samples, 'weak-$kind', total: 3);
        final report = <String, Object?>{
          'platform': Platform.operatingSystem,
          'scenario': 'controlled_$kind',
          'passed': false,
          'physicalDeviceAcceptance': false,
          'fixtureGroup': group,
          'rows': h.rows,
        };
        try {
          if (kind == 'headers') await f.control(group, 'headers');
          await h.mount();
          await h.push();
          if (kind == 'headers') {
            report['blocked'] = await f.waitFor(
              h,
              group,
              (s) => (s['heldHeaders'] as int) > 0,
            );
            await h.wait(3000);
            expect(demoReady(t), false);
            await f.control(group, 'good');
            await h.observe('headers_recovered');
          } else if (kind == 'cancel_exit') {
            await h.observe('before_cancel');
            await h.drag(1);
            await h.until(() => h.feed.index == 1);
            report['blocked'] = await f.waitFor(
              h,
              targetGroup,
              (s) => (s['heldHeaders'] as int) > 0,
            );
            expect(h.feed.switching, true);
            await h.drag(1);
            await h.until(() => h.feed.index == 2);
            await h.observe('latest_selection');
            final active = h.player;
            await f.control(targetGroup, 'good');
            await h.wait(700);
            expect(h.feed.index, 2);
            expect(identical(h.player, active), true);
            report['latestClose'] = await h.close();
            await f.control(targetGroup, 'headers');
            // A new route uses fresh resource identities, so a target which
            // was prepared after the previous release cannot mask this fault.
            await h.push();
            await h.observe('before_pending_exit');
            await h.drag(1);
            await h.until(() => h.feed.index == 1);
            await f.waitFor(h, targetGroup, (s) => (s['active'] as int) > 0);
            expect(h.feed.switching, true);
            report['close'] = await h.close();
            report['targetAfterClose'] = await f.waitFor(
              h,
              targetGroup,
              (s) => s['active'] == 0,
            );
            await f.control(targetGroup, 'good');
            await h.wait(700);
            expect(find.byType(VideoPlayer), findsNothing);
            await h.push();
            await h.observe('reopen_after_cancel');
          } else if (kind == 'timeout_retry') {
            await h.observe('before_timeout');
            await h.drag(1);
            await h.until(() => h.feed.index == 1);
            await f.waitFor(
              h,
              targetGroup,
              (s) => (s['heldHeaders'] as int) > 0,
            );
            final timeout = Stopwatch()..start();
            await h.until(() => h.feed.playbackError != null, ms: 45000);
            report['errorObservedAfterMs'] = timeout.elapsedMilliseconds;
            report['errorType'] = h.feed.playbackError.runtimeType.toString();
            await t.pump();
            expect(find.text('播放失败，点击重试'), findsOneWidget);
            report['blocked'] = await f.stats(targetGroup);
            await f.control(targetGroup, 'good');
            await t.tap(find.text('播放失败，点击重试'));
            await t.pump();
            await h.observe('timeout_explicit_retry');
          } else {
            await h.observe('before_starvation');
            await f.control(group, 'body');
            report['blocked'] = await f.waitFor(
              h,
              group,
              (s) => (s['heldBody'] as int) > 0,
            );
            final v = h.player, w = Stopwatch()..start();
            var last = (await v.position)!, stable = 0;
            while (stable < 800 &&
                w.elapsedMilliseconds < 16000 &&
                h.feed.playbackError == null) {
              await h.wait(150);
              final now = (await v.position)!;
              stable = (now - last).inMilliseconds.abs() < 60
                  ? stable + 150
                  : 0;
              last = now;
            }
            report['starvationObservedAfterMs'] = w.elapsedMilliseconds;
            report['stableClockMs'] = stable;
            report['positionAtStarvationMs'] = last.inMilliseconds;
            report['durationMs'] = v.value.duration.inMilliseconds;
            expect(stable, greaterThanOrEqualTo(800));
            expect(
              last,
              lessThan(v.value.duration - const Duration(seconds: 1)),
              reason: 'End of media cannot be counted as network starvation',
            );
            expect(h.playback.playingIntent, true);
            expect(h.feed.playbackError, isNull);
            await h.wait(1500);
            report['bufferHintPresent'] = find
                .text('视频缓冲中')
                .evaluate()
                .isNotEmpty;
            if (kind == 'pause') {
              await t.tap(
                find.byKey(const ValueKey('native-feed-play-toggle')),
              );
              await h.until(() => !h.playback.playingIntent);
            }
            final paused = (await v.position)!;
            await f.control(group, 'good');
            if (kind == 'pause') {
              await h.wait(1000);
              expect(h.playback.playingIntent, false);
              expect(
                ((await v.position)! - paused).inMilliseconds.abs(),
                lessThan(150),
              );
              await t.tap(
                find.byKey(const ValueKey('native-feed-play-toggle')),
              );
              await h.until(() => h.playback.playingIntent);
            }
            final recover = Stopwatch()..start();
            await h.observe('body_recovered');
            report['releaseToProgressAndFramesObservedMs'] =
                recover.elapsedMilliseconds;
            final native = h.playback.diagnostics['native'] as Map;
            report['bufferEvents'] = (native['events'] as List)
                .whereType<Map>()
                .where((e) => '${e['type']}'.startsWith('buffer_'))
                .toList();
          }
          report['close'] = await h.close();
          report['serverAfterClose'] = await f.waitFor(
            h,
            group,
            (s) => s['active'] == 0,
          );
          if (kind == 'cancel_exit' || kind == 'timeout_retry') {
            report['targetAfterFinalClose'] = await f.waitFor(
              h,
              targetGroup,
              (s) => s['active'] == 0,
            );
          }
          expect(
            t.view.physicalSize.height,
            greaterThan(t.view.physicalSize.width),
          );
          report['passed'] = true;
        } catch (e) {
          report['failureType'] = e.runtimeType.toString();
          if (demoFeed(t) != null) {
            await h.snapshot();
            report['diagnostics'] = h.feed.diagnostics;
          }
          rethrow;
        } finally {
          await f.control(group, 'good');
          await f.control(targetGroup, 'good');
          await h.cleanup();
          f.client.close(force: true);
          debugPrintSynchronously('BRIGHTON_SOAK_RESULT=${jsonEncode(report)}');
        }
      }, timeout: const Timeout(Duration(minutes: 3)));
    }
  }
}
