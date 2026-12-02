import 'dart:convert';

import 'package:brighton_native_avfoundation/brighton_native_avfoundation.dart'
    as backend;
import 'package:brighton_native_avfoundation/feed_session.dart';
import 'package:brighton_native_avfoundation/range_cache.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'parked decoded neighbours stop supply and resume the same player',
    (tester) async {
      backend.AVFoundationVideoPlayer.registerWith();
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      final samples = decodeVideoSamples(
        const String.fromEnvironment('VIDEO_SAMPLES'),
      );
      final fast = samples.firstWhere((s) => s.id == 'fast.mp4');
      final tail = samples.firstWhere((s) => s.id == 'tail.mp4');
      final run = DateTime.now().microsecondsSinceEpoch;
      BrightonIOSFeedEntry entry(String id, VideoSample sample) =>
          BrightonIOSFeedEntry(
            source: MediaSource(
              key: ResourceKey(
                tenant: 'pool-supply',
                permissionScope: 'test',
                contentId: '$run-$id',
                assetVersion: 'v1',
              ),
              uri: Uri.parse(sample.url).replace(
                queryParameters: {'mode': 'paced', 'tag': 'pool-$run-$id'},
              ),
              expectedETag: sample.etag,
            ),
            contentLength: sample.contentLength!,
          );
      final a = entry('a', fast), b = entry('b', fast), c = entry('c', tail);
      final feed = await BrightonIOSFeedSession.open(maxPlayers: 3);
      final monitors = <BrightonIOSRangeLease>[];
      final report = <String, Object?>{
        'scenario': 'ios_pool_supply',
        'passed': false,
      };
      Future<void> tick([int ms = 25]) async {
        await tester.pump(Duration(milliseconds: ms));
        await Future<void>.delayed(Duration(milliseconds: ms));
      }

      Future<T> frames<T>(Future<T> task) async {
        var done = false;
        final value = task.whenComplete(() => done = true);
        value.then<void>((_) {}, onError: (Object _, StackTrace _) {}).ignore();
        final watch = Stopwatch()..start();
        while (!done && watch.elapsedMilliseconds < 20000) {
          await tick();
        }
        expect(done, true);
        return value;
      }

      Future<void> progress() async {
        final start = (await feed.player!.position)!.inMilliseconds;
        final watch = Stopwatch()..start();
        while ((await feed.player!.position)!.inMilliseconds < start + 500 &&
            watch.elapsedMilliseconds < 6000) {
          await tick();
        }
        expect(
          (await feed.player!.position)!.inMilliseconds,
          greaterThanOrEqualTo(start + 500),
        );
      }

      Future<int> coverage(BrightonIOSRangeLease lease) async =>
          (await lease.stats()).cachedBytes;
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
                          child: VideoPlayer(
                            feed.player!,
                            key: ValueKey(feed.player),
                          ),
                        ),
                      ),
              ),
            ),
          ),
        );
        expect((await frames(feed.activate(a)))?['outcome'], 'committed');
        await progress();
        await frames(feed.warm(b));
        expect(feed.isReady(b), true);
        final parked = await feed.snapshot();
        final bPlayer = (parked['preparedSlots'] as List)
            .cast<Map>()
            .firstWhere((x) => x['targetMs'] == 0)['playerId'];
        final watchB = await BrightonIOSRangeCache().register(
          b.source,
          contentLength: b.contentLength,
        );
        monitors.add(watchB);
        await tick(500);
        final bBefore = await coverage(watchB);
        for (var i = 0; i < 40; i++) {
          await tick();
        }
        final bAfter = await coverage(watchB);
        final watch = Stopwatch()..start();
        expect(
          (await frames(feed.activate(c, holdPrevious: true)))?['outcome'],
          'committed',
        );
        final selectedMs = watch.elapsedMilliseconds;
        await progress();
        final watchA = await BrightonIOSRangeCache().register(
          a.source,
          contentLength: a.contentLength,
        );
        monitors.add(watchA);
        await tick(500);
        final aBefore = await coverage(watchA);
        final bBeforeC = await coverage(watchB);
        for (var i = 0; i < 40; i++) {
          await tick();
        }
        final aAfter = await coverage(watchA);
        final bAfterC = await coverage(watchB);
        final stable =
            bBefore == bAfter && aBefore == aAfter && bBeforeC == bAfterC;
        report.addAll({
          'standbyBefore': bBefore,
          'standbyAfter': bAfter,
          'oldBefore': aBefore,
          'oldAfter': aAfter,
          'standbyBeforeC': bBeforeC,
          'standbyAfterC': bAfterC,
          'parkingEffective': stable,
          'selectedColdMs': selectedMs,
          'selectedState': await feed.snapshot(),
          'standbyState': parked,
        });
        final reused = await frames(feed.activate(b, holdPrevious: true));
        expect(reused?['path'], 'l3_reuse');
        expect(reused?['playerId'], bPlayer);
        await progress();
        report.addAll({
          'reused': reused,
          'returnedState': await feed.snapshot(),
        });
        await frames(feed.setPlaying(false));
        expect(await frames(feed.seek(const Duration(seconds: 120))), true);
        final pausedPosition = (await feed.player!.position)!.inMilliseconds;
        expect(pausedPosition, closeTo(120000, 200));
        for (var i = 0; i < 20; i++) {
          await tick();
        }
        expect(
          (await feed.player!.position)!.inMilliseconds,
          closeTo(pausedPosition, 80),
        );
        report['pausedUncachedSeek'] = await feed.snapshot();
        await frames(feed.setPlaying(true));
        await progress();
        expect(stable, const bool.fromEnvironment('EXPECT_SUPPLY_PARKED'));
        report['passed'] = true;
      } finally {
        await tester.pumpWidget(const SizedBox());
        await feed.close();
        for (final monitor in monitors) {
          await monitor.release();
        }
        report['closed'] = true;
        debugPrintSynchronously(
          'BRIGHTON_POOL_SUPPLY_JSON=${jsonEncode(report)}',
        );
      }
    },
  );
}
