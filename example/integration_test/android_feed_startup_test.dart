import 'dart:convert';

import 'package:brighton_native_android/brighton_native_android.dart'
    as backend;
import 'package:brighton_native_android/feed_session.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'Feed starts from a validated short prefix before a six-second supply stall ends',
    (tester) async {
      backend.AndroidVideoPlayer.registerWith();
      final sample = decodeVideoSamples(
        const String.fromEnvironment('VIDEO_SAMPLES'),
      ).first;
      final feed = await BrightonAndroidFeedSession.open(maxPlayers: 3);
      final source = MediaSource(
        key: ResourceKey(
          tenant: 'batch15',
          permissionScope: 'fixtures',
          contentId: 'startup-${DateTime.now().microsecondsSinceEpoch}',
          assetVersion: 'v1',
        ),
        uri: Uri.parse(sample.url).replace(
          queryParameters: {
            'mode': 'startup_stall',
            'tag': 'startup-${DateTime.now().microsecondsSinceEpoch}',
          },
        ),
        expectedETag: sample.etag,
      );
      final report = <String, Object?>{
        'schema': 1,
        'scenario': 'android_short_startup_window',
        'upstreamStallMs': 6000,
        'passed': false,
        'physicalDeviceAcceptance': false,
      };
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: AnimatedBuilder(
                animation: feed,
                builder: (_, _) => feed.player == null
                    ? const SizedBox()
                    : BrightonAndroidFeedView(session: feed),
              ),
            ),
          ),
        );
        final watch = Stopwatch()..start();
        var done = false;
        final pending = feed.activate(
          BrightonAndroidFeedEntry(
            source: source,
            contentLength: sample.contentLength!,
          ),
        );
        pending.then<void>(
          (_) {
            done = true;
          },
          onError: (Object _, StackTrace _) {
            done = true;
          },
        );
        while (!done && watch.elapsedMilliseconds < 8000) {
          await tester.pump(const Duration(milliseconds: 20));
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        final receipt = await pending;
        final elapsed = watch.elapsedMilliseconds;
        expect(receipt?['outcome'], 'committed');
        expect(elapsed, lessThan(3500));
        await feed.warm(
          BrightonAndroidFeedEntry(
            source: MediaSource(
              key: ResourceKey(
                tenant: 'batch15',
                permissionScope: 'fixtures',
                contentId: 'deferred-${DateTime.now().microsecondsSinceEpoch}',
                assetVersion: 'v1',
              ),
              uri: Uri.parse(sample.url),
              expectedETag: sample.etag,
            ),
            contentLength: sample.contentLength!,
          ),
        );
        expect(
          feed.history.any((row) => row['type'] == 'warm_deferred_current'),
          isTrue,
        );
        expect(((await feed.snapshot())['players'] as List).length, 1);
        report['neighbourDeferredForCurrent'] = true;
        await feed.setPlaying(false);
        final native = await feed.snapshot();
        final active = (native['players'] as List).cast<Map>().singleWhere(
          (p) => p['playerId'] == native['activePlayerId'],
        );
        expect(active['bufferedPositionMs'], greaterThanOrEqualTo(250));
        expect(active['bufferedPositionMs'], lessThan(1000));
        expect(native['playingIntent'], isFalse);
        expect(native['audioOwnerPlayerId'], isNull);
        report.addAll({
          'passed': true,
          'startupMs': elapsed,
          'bufferedPositionMs': active['bufferedPositionMs'],
          'receipt': receipt,
          'native': native,
        });
      } finally {
        await feed.close();
        await tester.pumpWidget(const SizedBox());
        report['closed'] = true;
        debugPrintSynchronously('BRIGHTON_STARTUP_JSON=${jsonEncode(report)}');
      }
    },
  );
}
