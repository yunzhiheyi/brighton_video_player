import 'feed_demo_probe.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:brighton_native_avfoundation/brighton_native_avfoundation.dart'
    as backend;
import 'package:brighton_native_avfoundation/feed_session.dart';
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_native_avfoundation/range_cache.dart';
import 'package:brighton_native_avfoundation/src/messages.g.dart' as wire;
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player_example/main.dart' as app;
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final run = DateTime.now().millisecondsSinceEpoch;
  late List<VideoSample> samples;
  final report = <String, Object?>{
    'schema': 1,
    'route': 'ios_native_feed',
    'visibleFrameAcceptance': 'not_evaluated',
    'physicalDeviceAcceptance': false,
  };
  setUpAll(() async {
    expect(Platform.isIOS, isTrue);
    backend.AVFoundationVideoPlayer.registerWith();
    await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    samples = decodeVideoSamples(const String.fromEnvironment('VIDEO_SAMPLES'));
    expect(samples, hasLength(2));
  });
  BrightonIOSFeedEntry entry(
    String id,
    int sample, {
    int target = 0,
    String? etag,
    String? mode,
  }) => BrightonIOSFeedEntry(
    source: MediaSource(
      key: ResourceKey(
        tenant: 'native-feed-$run',
        permissionScope: 'authorized',
        contentId: id,
        assetVersion: 'v1',
      ),
      uri: mode == null
          ? Uri.parse(samples[sample].url)
          : Uri.parse(samples[sample].url).replace(
              queryParameters: {'mode': mode, 'tag': 'buffer-$id-$run'},
            ),
      expectedETag: etag ?? samples[sample].etag,
    ),
    contentLength: samples[sample].contentLength!,
    target: Duration(milliseconds: target),
  );
  void save(String name, Object value) {
    report[name] = value;
    debugPrintSynchronously('BRIGHTON_IOS_FEED_JSON=${jsonEncode(report)}');
  }

  Future<void> settle<T>(
    WidgetTester tester,
    Future<T> pending, {
    int seconds = 18,
  }) async {
    var done = false;
    Object? error;
    unawaited(
      pending.then(
        (_) {
          done = true;
        },
        onError: (Object e, StackTrace s) {
          error = e;
          done = true;
        },
      ),
    );
    final watch = Stopwatch()..start();
    while (!done && watch.elapsed < Duration(seconds: seconds)) {
      await tester.pump(const Duration(milliseconds: 30));
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    expect(done, isTrue, reason: 'Feed operation must settle');
    if (error != null) throw error!;
  }

  Future<void> mount(WidgetTester tester, BrightonIOSFeedSession feed) =>
      tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AnimatedBuilder(
              animation: feed,
              builder: (_, _) {
                final player = feed.player;
                return player == null
                    ? const SizedBox()
                    : Center(
                        child: AspectRatio(
                          aspectRatio: player.value.aspectRatio,
                          child: VideoPlayer(player, key: ValueKey(player)),
                        ),
                      );
              },
            ),
          ),
        ),
      );
  void exclusive(Map<String, Object?> state) {
    final players = state['players'] as List;
    expect(players.length, lessThanOrEqualTo(2));
    final audible = players.where((p) => (p as Map)['muted'] == false).toList();
    expect(audible.length, lessThanOrEqualTo(1));
    for (final p in players.cast<Map>()) {
      if (p['playerId'] != state['activePlayerId']) {
        expect(p['rate'], 0);
        expect(p['muted'], isTrue);
      }
    }
  }

  for (final scenario in ['prediction', 'selection', 'pause']) {
    testWidgets('latest work preempts slow native initialization: $scenario', (
      tester,
    ) async {
      final feed = await BrightonIOSFeedSession.open();
      final states = <Map<String, Object?>>[];
      final id = 'preempt-$scenario';
      final oldEntry = entry(id, 0, mode: 'slow_headers');
      try {
        await mount(tester, feed);
        await settle(tester, feed.activate(entry('$id-active', 0)));
        final old = scenario == 'selection'
            ? feed.activate(oldEntry).then<Object?>((value) => value)
            : feed.warm(oldEntry).then<Object?>((_) => null);
        old.ignore();
        final client = HttpClient();
        var originPending = false;
        try {
          final clock = Stopwatch()..start();
          while (!originPending && clock.elapsedMilliseconds < 2000) {
            await tester.pump(const Duration(milliseconds: 20));
            await Future<void>.delayed(const Duration(milliseconds: 20));
            final req = await client.getUrl(
              Uri.parse(samples.first.url).resolve('/_stats'),
            );
            final res = await req.close();
            final counts =
                jsonDecode(await utf8.decoder.bind(res).join()) as Map;
            originPending = (counts['buffer-$id-$run'] as int? ?? 0) > 0;
          }
        } finally {
          client.close(force: true);
        }
        expect(
          originPending,
          isTrue,
          reason: 'The old origin must actually be waiting for headers',
        );
        final before = await feed.snapshot();
        exclusive(before);
        expect((before['players'] as List).length, 2);
        states.add(before);
        final watch = Stopwatch()..start();
        Map<String, Object?>? receipt;
        final latestEntry = entry('$id-final', 1);
        if (scenario == 'pause') {
          await settle(tester, feed.setPlaying(false), seconds: 4);
        } else {
          final passed = [
            feed.activate(entry('$id-passed-c', 0)),
            feed.activate(entry('$id-passed-d', 1)),
          ];
          final taking = feed.activate(latestEntry);
          expect(feed.toJson()['pendingWorkCount'], 1);
          await settle(tester, taking, seconds: 4);
          receipt = await taking;
          expect(await Future.wait(passed), [null, null]);
          expect(receipt?['outcome'], 'committed');
          expect(feed.activeEntry!.source.key, latestEntry.source.key);
        }
        final elapsed = watch.elapsedMilliseconds;
        await old;
        final after = await feed.snapshot();
        exclusive(after);
        states.add(after);
        expect(
          elapsed,
          lessThan(2000),
          reason: 'Must not wait out the old three-second origin header delay',
        );
        final cancellation = feed.history.lastWhere(
          (e) => e['type'] == 'initialization_cancelled',
        );
        expect(cancellation['resourceDigest'], oldEntry.source.key.digest);
        expect(cancellation['cancelToReleaseMs'], lessThan(1500));
        // Let the obsolete origin finish; it must not reappear or steal sound.
        await tester.pump(const Duration(milliseconds: 3200));
        await Future<void>.delayed(const Duration(milliseconds: 3200));
        final late = await feed.snapshot();
        exclusive(late);
        states.add(late);
        expect((late['players'] as List).length, 1);
        if (scenario == 'pause') {
          expect(late['playingIntent'], isFalse);
          expect(late['audioOwnerPlayerId'], isNull);
        } else {
          expect(feed.activeEntry!.source.key, latestEntry.source.key);
          expect(late['activePlayerId'], receipt!['playerId']);
        }
        save('preemption_$scenario', {
          'originHeaderDelayMs': 3000,
          'oldOriginPending': originPending,
          'latestSettledMs': elapsed,
          'cancellation': cancellation,
          'receipt': receipt,
          'states': states,
          'noPreloadReadyWait': true,
          'pendingWorkCount': feed.toJson()['pendingWorkCount'],
          'lateOriginDidNotCommit': !(late['events'] as List).cast<Map>().any(
            (e) =>
                e['type'] == 'committed' &&
                e['resourceDigest'] == oldEntry.source.key.digest,
          ),
        });
      } finally {
        await feed.close();
        await tester.pumpWidget(const SizedBox());
      }
    });
  }
  testWidgets(
    'retains decoded standby and reuses player item texture with exclusive audio',
    (tester) async {
      final feed = await BrightonIOSFeedSession.open();
      try {
        await mount(tester, feed);
        final a = entry('reuse-a', 0), b = entry('reuse-b', 1, target: 2000);
        final cold = feed.activate(a);
        await settle(tester, cold);
        expect((await cold)?['outcome'], 'committed');
        final old = feed.player!;
        await settle(tester, feed.warm(b));
        expect(feed.standbyReady, isTrue);
        final before = await feed.snapshot();
        exclusive(before);
        final next = (before['players'] as List).cast<Map>().singleWhere(
          (p) => p['playerId'] != before['activePlayerId'],
        );
        final start = next['positionMs'];
        await tester.pump(const Duration(milliseconds: 150));
        await Future<void>.delayed(const Duration(milliseconds: 150));
        final waiting = await feed.snapshot();
        exclusive(waiting);
        expect(
          (waiting['players'] as List).cast<Map>().singleWhere(
            (p) => p['playerId'] == next['playerId'],
          )['positionMs'],
          start,
        );
        final switchB = feed.activate(b);
        await settle(tester, switchB);
        final result = (await switchB)!;
        expect(result['outcome'], 'committed');
        expect(result['path'], 'l3_reuse');
        expect(result['playerId'], next['playerId']);
        expect(result['textureId'], next['textureId']);
        expect(identical(feed.player, old), isFalse);
        final after = await feed.snapshot();
        exclusive(after);
        expect(after['players'] as List, hasLength(1));
        expect(after['audioOwnerPlayerId'], result['playerId']);
        await tester.pump(const Duration(milliseconds: 550));
        await Future<void>.delayed(const Duration(milliseconds: 550));
        final continuingPosition =
            (await feed.player!.position)!.inMilliseconds;
        expect(continuingPosition, greaterThan(2400));
        final output = BrightonAVFrameSource();
        final nextFrame = Completer<BrightonOutputFrame>();
        final subscription = output.watch(feed.player!).listen((frame) {
          if (!nextFrame.isCompleted) nextFrame.complete(frame);
        });
        await output.arm(
          feed.player!,
          BrightonFrameRequest(
            ticket: 5001,
            resourceDigest: b.source.key.digest,
            sessionId: 1,
            generation: 1,
            operationId: 1,
            surfaceGeneration: 1,
          ),
        );
        await settle(tester, nextFrame.future);
        final progressingFrame = await nextFrame.future;
        expect(
          progressingFrame.evidence,
          BrightonFrameEvidence.textureBufferProvided,
        );
        expect(progressingFrame.pts!.inMilliseconds, greaterThan(2400));
        await subscription.cancel();
        save('reuse', {
          'continuingPositionMs': continuingPosition,
          'progressingFrame': progressingFrame.toJson(),
          'before': before,
          'waiting': waiting,
          'result': result,
          'after': after,
          'history': feed.history,
        });
      } finally {
        await feed.close();
        await tester.pumpWidget(const SizedBox());
      }
    },
  );

  testWidgets('unconsumed target rolls back to previous audio owner', (
    tester,
  ) async {
    final feed = await BrightonIOSFeedSession.open();
    try {
      await mount(tester, feed);
      await settle(tester, feed.activate(entry('rollback-a', 0)));
      final old = feed.player!;
      final b = entry('rollback-b', 1);
      await settle(tester, feed.warm(b));
      // Keep only A mounted. B's decoded buffer never reaches a raster callback.
      await tester.pumpWidget(MaterialApp(home: VideoPlayer(old)));
      final switchB = feed.activate(b);
      await settle(tester, switchB);
      final result = (await switchB)!;
      expect(result['outcome'], 'rolled_back');
      expect(result['reason'], 'output_not_consumed');
      expect(identical(feed.player, old), isTrue);
      final state = await feed.snapshot();
      exclusive(state);
      expect(state['audioOwnerPlayerId'], state['activePlayerId']);
      expect(state['players'] as List, hasLength(1));
      save('rollback', {'result': result, 'state': state});
    } finally {
      await feed.close();
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets(
    'pause revokes pending handoff and cannot resume from late completion',
    (tester) async {
      final feed = await BrightonIOSFeedSession.open();
      try {
        await mount(tester, feed);
        await settle(tester, feed.activate(entry('pause-a', 0)));
        final old = feed.player!;
        final b = entry('pause-b', 1);
        await settle(tester, feed.warm(b));
        await tester.pumpWidget(MaterialApp(home: VideoPlayer(old)));
        final taking = feed.activate(b);
        // Wait for a real native consumption wait, then revoke it.
        final wait = Stopwatch()..start();
        Map<String, Object?> waiting;
        do {
          await tester.pump(const Duration(milliseconds: 30));
          await Future<void>.delayed(const Duration(milliseconds: 30));
          waiting = await feed.snapshot();
        } while (waiting['pendingPlayerId'] == null &&
            wait.elapsed < const Duration(seconds: 2));
        expect(waiting['pendingPlayerId'], isNotNull);
        final paused = feed.setPlaying(false);
        await settle(tester, paused);
        await settle(tester, taking);
        final state = await feed.snapshot();
        exclusive(state);
        expect(state['playingIntent'], isFalse);
        expect(state['audioOwnerPlayerId'], isNull);
        expect(
          (state['players'] as List).cast<Map>().every(
            (p) => p['rate'] == 0 && p['muted'] == true,
          ),
          isTrue,
        );
        save('pause', {'result': await taking, 'state': state});
      } finally {
        await feed.close();
        await tester.pumpWidget(const SizedBox());
      }
    },
  );

  testWidgets('rapid new selection wins without a third player', (
    tester,
  ) async {
    final feed = await BrightonIOSFeedSession.open();
    try {
      await mount(tester, feed);
      await settle(tester, feed.activate(entry('rapid-a', 0)));
      final b = entry('rapid-b', 1), c = entry('rapid-c', 0, target: 2000);
      final warmB = feed.warm(b);
      final skippedB = feed.activate(b);
      final finalC = feed.activate(c);
      await settle(tester, finalC);
      await settle(tester, warmB);
      await settle(tester, skippedB);
      final result = (await finalC)!;
      expect(result['outcome'], 'committed');
      expect(feed.activeEntry?.source.key, c.source.key);
      final state = await feed.snapshot();
      exclusive(state);
      save('rapid', {
        'skipped': await skippedB,
        'result': result,
        'state': state,
      });
    } finally {
      await feed.close();
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('disabled L3 keeps data and reparses through a single player', (
    tester,
  ) async {
    final feed = await BrightonIOSFeedSession.open(allowL3: false);
    try {
      await mount(tester, feed);
      await settle(tester, feed.activate(entry('l2-a', 0)));
      final b = entry('l2-b', 1);
      await settle(tester, feed.warm(b));
      expect(feed.standbyReady, isFalse);
      final before = await feed.snapshot();
      expect(before['players'] as List, hasLength(1));
      final taking = feed.activate(b);
      await settle(tester, taking);
      final result = (await taking)!;
      expect(result['outcome'], 'committed');
      expect(result['path'], 'data_only_reprepare');
      final after = await feed.snapshot();
      exclusive(after);
      expect(after['allowL3'], isFalse);
      save('fallback', {
        'before': before,
        'result': result,
        'after': after,
        'history': feed.history,
      });
    } finally {
      await feed.close();
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets(
    'failed warm and background cannot acquire audio or survive close',
    (tester) async {
      final feed = await BrightonIOSFeedSession.open();
      await mount(tester, feed);
      try {
        await settle(tester, feed.activate(entry('failure-a', 0)));
        await settle(tester, feed.warm(entry('failure-b', 1, etag: '"wrong"')));
        expect(feed.standbyReady, isFalse);
        await settle(tester, feed.suspend());
        final state = await feed.snapshot();
        exclusive(state);
        expect(state['playingIntent'], isFalse);
        expect(state['audioOwnerPlayerId'], isNull);
        await feed.foreground();
        final paused = await feed.snapshot();
        expect(paused['playingIntent'], isFalse);
        save('failureAndBackground', {
          'state': state,
          'resumedState': paused,
          'history': feed.history,
        });
      } finally {
        await feed.close();
        await tester.pumpWidget(const SizedBox());
      }
      final reopen = await BrightonIOSFeedSession.open();
      expect((await reopen.snapshot())['players'] as List, isEmpty);
      await reopen.close();
    },
  );

  testWidgets(
    'native rejects wrong target digest stale generation and third player',
    (tester) async {
      const channel = MethodChannel('brighton.dev/ios_feed');
      final opened = (await channel.invokeMapMethod<String, Object?>('open'))!;
      final token = opened['feedToken'];
      final leases = <BrightonIOSRangeLease>[];
      final players = <VideoPlayerController>[];
      try {
        for (var index = 0; index < 2; index++) {
          final e = entry('guard-$index', index);
          final lease = await BrightonIOSRangeCache().register(
            e.source,
            contentLength: e.contentLength,
          );
          leases.add(lease);
          final player = VideoPlayerController.networkUrl(
            lease.playbackUri,
            videoPlayerOptions: VideoPlayerOptions(
              allowBackgroundPlayback: true,
            ),
          );
          players.add(player);
          await player.initialize();
        }
        // Identifier access stays in this pinned-backend integration boundary.
        // ignore: invalid_use_of_visible_for_testing_member
        final id = players.last.playerId;
        Future<Map<String, Object?>?> call(
          String method,
          Map<String, Object?> args,
        ) => channel.invokeMapMethod<String, Object?>(method, {
          'feedToken': token,
          ...args,
        });
        final wrong = await call('prepare', {
          'generation': 1,
          'playerId': id,
          'resourceDigest': 'f' * 64,
          'targetMs': 0,
          'deep': true,
        });
        expect(wrong?['outcome'], 'unavailable');
        final prepared = await call('prepare', {
          'generation': 2,
          'playerId': id,
          'resourceDigest': leases.last.source.key.digest,
          'targetMs': 0,
          'deep': true,
        });
        expect(prepared?['outcome'], 'ready');
        final wrongTarget = await call('take', {
          'generation': 3,
          'playerId': id,
          'resourceDigest': leases.last.source.key.digest,
          'targetMs': 6000,
          'oldPlayerId': null,
        });
        expect(wrongTarget?['outcome'], 'unavailable');
        final stale = await call('take', {
          'generation': 2,
          'playerId': id,
          'resourceDigest': leases.last.source.key.digest,
          'targetMs': 0,
          'oldPlayerId': null,
        });
        expect(stale?['outcome'], 'stale');
        await expectLater(
          wire.AVFoundationVideoPlayerApi().createForTextureView(
            wire.CreationOptions(
              uri: leases.first.playbackUri.toString(),
              httpHeaders: {},
            ),
          ),
          throwsA(isA<PlatformException>()),
        );
        await players.first.play();
        await players.first.setVolume(1);
        final state = (await call('snapshot', {}))!;
        expect(state['players'] as List, hasLength(2));
        expect(
          (state['players'] as List).cast<Map>().every(
            (p) => p['rate'] == 0 && p['muted'] == true,
          ),
          isTrue,
        );
        save('nativeGuards', {
          'wrongDigest': wrong?['outcome'],
          'wrongTarget': wrongTarget?['outcome'],
          'stale': stale?['outcome'],
          'thirdRejected': true,
          'playerCount': (state['players'] as List).length,
        });
      } finally {
        for (final player in players) {
          await player.dispose();
        }
        for (final lease in leases) {
          await lease.release();
        }
        await channel.invokeMethod<void>('close', {'feedToken': token});
      }
    },
  );

  testWidgets(
    'budget reduction retires decoded standby and paused cold fallback stays paused',
    (tester) async {
      final feed = await BrightonIOSFeedSession.open();
      try {
        await mount(tester, feed);
        await settle(tester, feed.activate(entry('budget-a', 0)));
        final b = entry('budget-b', 1);
        await settle(tester, feed.warm(b));
        expect(feed.standbyReady, isTrue);
        await settle(tester, feed.disableL3());
        expect(feed.standbyReady, isFalse);
        expect((await feed.snapshot())['players'] as List, hasLength(1));
        await settle(tester, feed.setPlaying(false));
        final taking = feed.activate(b);
        await settle(tester, taking);
        final result = (await taking)!;
        expect(result['outcome'], 'committed');
        expect(result['path'], 'data_only_reprepare');
        expect(result['evidence'], 'cold_texture_buffer_provided');
        final state = await feed.snapshot();
        exclusive(state);
        expect(state['playingIntent'], isFalse);
        expect(state['audioOwnerPlayerId'], isNull);
        expect(
          (state['players'] as List).cast<Map>().every(
            (p) => p['rate'] == 0 && p['muted'] == true,
          ),
          isTrue,
        );
        save('budgetReduction', {'result': result, 'state': state});
      } finally {
        await feed.close();
        await tester.pumpWidget(const SizedBox());
      }
    },
  );

  testWidgets(
    'changed standby position invalidates L3 and rebuilds the selected slot',
    (tester) async {
      final feed = await BrightonIOSFeedSession.open();
      try {
        await mount(tester, feed);
        await settle(tester, feed.activate(entry('invalid-a', 0)));
        final b = entry('invalid-b', 1);
        await settle(tester, feed.warm(b));
        final before = await feed.snapshot();
        final preparedID = before['preparedPlayerId'] as int;
        final nativePlayer = wire.VideoPlayerInstanceApi(
          messageChannelSuffix: preparedID.toString(),
        );
        await nativePlayer.seekTo(2000);
        final invalid = await feed.snapshot();
        expect(invalid['preparedReady'], isFalse);
        final taking = feed.activate(b);
        await settle(tester, taking);
        final result = (await taking)!;
        expect(result['outcome'], 'committed');
        expect(result['path'], 'cold');
        expect(result['playerId'], isNot(preparedID));
        final after = await feed.snapshot();
        exclusive(after);
        save('invalidatedStandby', {
          'previousPlayerId': preparedID,
          'invalidState': invalid,
          'result': result,
          'after': after,
        });
      } finally {
        await feed.close();
        await tester.pumpWidget(const SizedBox());
      }
    },
  );

  for (final pauseAtStall in [false, true]) {
    testWidgets(
      pauseAtStall
          ? 'late origin data cannot resume a paused Feed'
          : 'current Feed recovers after a real origin buffering gap',
      (tester) async {
        final feed = await BrightonIOSFeedSession.open();
        BrightonIOSRangeLease? monitor;
        try {
          await mount(tester, feed);
          final media = entry(
            'buffer-${pauseAtStall ? 'pause' : 'play'}',
            0,
            mode: 'burst_stall',
          );
          await settle(tester, feed.activate(media));
          if (pauseAtStall) {
            monitor = await BrightonIOSRangeCache().register(
              media.source,
              contentLength: media.contentLength,
            );
          }
          final states = <Map<String, Object?>>[];
          var stalled = false;
          var recovered = false;
          int? pausePosition;
          int? lateDataCachedBytes;
          final watch = Stopwatch()..start();
          while (watch.elapsed < const Duration(seconds: 10)) {
            await tester.pump(const Duration(milliseconds: 50));
            await Future<void>.delayed(const Duration(milliseconds: 50));
            final state = await feed.snapshot();
            states.add(state);
            final active = (state['players'] as List).cast<Map>().singleWhere(
              (p) => p['playerId'] == state['activePlayerId'],
            );
            if (!stalled &&
                (active['bufferEmpty'] == true ||
                    active['bufferGateClosed'] == true) &&
                active['positionMs'] > 1000) {
              stalled = true;
              if (pauseAtStall) {
                await feed.setPlaying(false);
                pausePosition = (await feed.player!.position)!.inMilliseconds;
              }
            }
            if (stalled &&
                !pauseAtStall &&
                active['rate'] > 0 &&
                active['bufferEmpty'] == false &&
                active['positionMs'] > 3500 &&
                active['bufferedAheadMs'] > 1000) {
              recovered = true;
              break;
            }
            if (stalled &&
                pauseAtStall &&
                (await monitor!.stats()).cachedBytes == media.contentLength) {
              lateDataCachedBytes = media.contentLength;
              await tester.pump(const Duration(milliseconds: 500));
              await Future<void>.delayed(const Duration(milliseconds: 500));
              final after = await feed.snapshot();
              final p = (after['players'] as List).cast<Map>().single;
              expect(after['playingIntent'], isFalse);
              expect(after['audioOwnerPlayerId'], isNull);
              expect(p['rate'], 0);
              expect(p['muted'], isTrue);
              expect((p['positionMs'] as int) - pausePosition!, lessThan(80));
              recovered = true;
              states.add(after);
              break;
            }
          }
          save(pauseAtStall ? 'bufferPause' : 'bufferRecovery', {
            'stalled': stalled,
            'resolved': recovered,
            'pausedIntentPreserved': pauseAtStall,
            'pausePositionMs': pausePosition,
            'lateDataCachedBytes': lateDataCachedBytes,
            'states': states,
          });
          expect(stalled && recovered, isTrue);
        } finally {
          await monitor?.release();
          await feed.close();
          await tester.pumpWidget(const SizedBox());
        }
      },
    );
  }

  testWidgets(
    'actual portrait Feed page swipes up down with texture in each resource page',
    (tester) async {
      await app.main();
      await tester.pumpAndSettle(const Duration(milliseconds: 50));
      await tester.ensureVisible(find.text('原生 Feed 预载'));
      await tester.tap(find.text('原生 Feed 预载'));
      final watch = Stopwatch()..start();
      while (!demoNeighbourReady(tester) &&
          watch.elapsed < const Duration(seconds: 15)) {
        await tester.pump(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(demoNeighbourReady(tester), isTrue);
      expect(
        tester.view.physicalSize.height,
        greaterThan(tester.view.physicalSize.width),
      );
      final pager = find.byKey(const ValueKey('brighton-feed-pages'));
      final height = tester.getSize(pager).height;
      final oldVideo = find.byKey(const ValueKey('brighton-feed-video-0'));
      final topBeforeDrag = tester.getTopLeft(oldVideo).dy;
      final gesture = await tester.startGesture(tester.getCenter(pager));
      await gesture.moveBy(Offset(0, -height * .25));
      await tester.pump(const Duration(milliseconds: 50));
      expect(
        tester.getTopLeft(oldVideo).dy,
        lessThan(topBeforeDrag - height * .1),
      );
      await gesture.moveBy(Offset(0, -height * .55));
      await gesture.up();
      final switchWatch = Stopwatch()..start();
      while (!demoReused(tester) &&
          switchWatch.elapsed < const Duration(seconds: 10)) {
        await tester.pump(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(demoReused(tester), isTrue);
      expect(
        find.byKey(const ValueKey('brighton-feed-video-1')),
        findsOneWidget,
      );
      await tester.drag(pager, Offset(0, height * .8));
      final reverseWatch = Stopwatch()..start();
      while ((find
                  .byKey(const ValueKey('brighton-feed-video-0'))
                  .evaluate()
                  .isEmpty ||
              !demoReady(tester)) &&
          reverseWatch.elapsed < const Duration(seconds: 15)) {
        await tester.pump(const Duration(milliseconds: 50));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(
        find.byKey(const ValueKey('brighton-feed-video-0')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.tap(find.byTooltip('暂停'));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.byIcon(Icons.arrow_back));
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pumpAndSettle();
      expect(find.text('Brighton Video Player'), findsOneWidget);
      expect(
        tester.view.physicalSize.height,
        greaterThan(tester.view.physicalSize.width),
      );
      save('portraitPage', {
        'passed': true,
        'portrait': true,
        'swipedUpAndDown': true,
        'textureMovesWithPage': true,
        'releasedBeforeReturn': true,
      });
      await tester.pumpWidget(const SizedBox());
    },
  );
}
