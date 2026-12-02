import 'dart:async';
import 'dart:convert';

import 'package:brighton_native_android/brighton_native_android.dart'
    as backend;
import 'package:brighton_native_android/feed_session.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'latest cold selection holds old supply and retained slot resumes',
    (tester) async {
      backend.AndroidVideoPlayer.registerWith();
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      final sample = decodeVideoSamples(
        const String.fromEnvironment('VIDEO_SAMPLES'),
      ).first;
      final feed = await BrightonAndroidFeedSession.open(maxPlayers: 3);
      final run = DateTime.now().microsecondsSinceEpoch;
      BrightonAndroidFeedEntry entry(String id, String mode) =>
          BrightonAndroidFeedEntry(
            source: MediaSource(
              key: ResourceKey(
                tenant: 'batch16',
                permissionScope: 'fixtures',
                contentId: '$id-$run',
                assetVersion: 'v1',
              ),
              uri: Uri.parse(sample.url).replace(
                queryParameters: {'mode': mode, 'tag': 'priority-$id-$run'},
              ),
              expectedETag: sample.etag,
            ),
            contentLength: sample.contentLength!,
          );
      Future<void> tick([int ms = 30]) async {
        await tester.pump(Duration(milliseconds: ms));
        await Future<void>.delayed(Duration(milliseconds: ms));
      }

      Future<T> runWithFrames<T>(Future<T> pending) async {
        var done = false;
        final handled = pending.whenComplete(() => done = true);
        // Attach a handler immediately; the awaited future below still propagates.
        unawaited(
          handled.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
        );
        final watch = Stopwatch()..start();
        while (!done && watch.elapsedMilliseconds < 25000) {
          await tick();
        }
        expect(done, isTrue);
        return handled;
      }

      Map player(Map state, Object? id) => (state['players'] as List)
          .cast<Map>()
          .singleWhere((p) => p['playerId'] == id);
      final report = <String, Object?>{
        'schema': 1,
        'scenario': 'selected_supply_priority',
        'passed': false,
        'physicalDeviceAcceptance': false,
      };
      final a = entry('a', 'slow'), b = entry('b', 'slow_headers');
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: AnimatedBuilder(
                animation: feed,
                builder: (_, _) => BrightonAndroidFeedView(session: feed),
              ),
            ),
          ),
        );
        expect(
          (await runWithFrames(feed.activate(a)))?['outcome'],
          'committed',
        );
        final initial = await feed.snapshot();
        final old = initial['activePlayerId'];
        expect(player(initial, old)['bufferRole'], 'selected');
        final pending = feed.activate(b, holdPrevious: true);
        var held = await feed.snapshot();
        for (
          var n = 0;
          n < 40 && player(held, old)['bufferRole'] != 'held';
          n++
        ) {
          await tick();
          held = await feed.snapshot();
        }
        expect(player(held, old)['bufferRole'], 'held');
        expect(player(held, old)['playWhenReady'], false);
        expect(player(held, old)['volume'], 0);
        report['duringColdSelection'] = held;
        expect((await runWithFrames(pending))?['outcome'], 'committed');
        // Let the in-flight extractor sample reach its bounded load checkpoint.
        for (var n = 0; n < 100; n++) {
          await tick();
        }
        final parked = await feed.snapshot();
        final oldBuffer = player(parked, old)['bufferedPositionMs'] as int;
        for (var n = 0; n < 35; n++) {
          await tick();
        }
        final stable = await feed.snapshot();
        expect(player(stable, old)['bufferRole'], 'held');
        expect(player(stable, old)['bufferedPositionMs'], oldBuffer);
        expect(oldBuffer, lessThan(7900));
        report['heldBufferStableMs'] = 1050;
        report['heldBufferedPositionMs'] = oldBuffer;
        final current = stable['activePlayerId'];
        expect(player(stable, current)['bufferRole'], 'selected');
        expect(
          (await runWithFrames(
            feed.activate(a, holdPrevious: true),
          ))?['outcome'],
          'committed',
        );
        final resumed = await feed.snapshot();
        final selected = resumed['activePlayerId'];
        expect(player(resumed, selected)['bufferRole'], 'selected');
        final start = player(resumed, selected)['positionMs'] as int;
        var progress = resumed;
        final watch = Stopwatch()..start();
        while ((player(progress, selected)['positionMs'] as int) - start <
                500 &&
            watch.elapsedMilliseconds < 5000) {
          await tick();
          progress = await feed.snapshot();
        }
        expect(
          (player(progress, selected)['positionMs'] as int) - start,
          greaterThanOrEqualTo(500),
        );
        expect((progress['players'] as List).length, lessThanOrEqualTo(3));
        report.addAll({
          'passed': true,
          'resumed': progress,
          'events': feed.history,
        });
      } catch (error) {
        report['error'] = error.toString();
        report['events'] = feed.history;
        try {
          report['failureNative'] = await feed.snapshot();
        } catch (_) {}
        rethrow;
      } finally {
        try {
          await feed.close();
        } catch (error) {
          report['closeError'] = error.toString();
          report['passed'] = false;
        }
        await tester.pumpWidget(const SizedBox());
        report['closed'] = !report.containsKey('closeError');
        debugPrintSynchronously('BRIGHTON_PRIORITY_JSON=${jsonEncode(report)}');
        expect(report['closed'], isTrue);
      }
    },
  );
}
