import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:brighton_native_android/feed_playback.dart';
import 'package:brighton_native_avfoundation/feed_playback.dart';
import 'package:brighton_video_player/brighton_feed.dart';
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
    'cached distant head starts while the uncached upstream delays headers three seconds',
    (tester) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      final sample = decodeVideoSamples(
        const String.fromEnvironment('VIDEO_SAMPLES'),
      ).first;
      final BrightonFeedPlayback playback = Platform.isIOS
          ? BrightonIOSFeedPlayback()
          : BrightonAndroidFeedPlayback();
      final run = DateTime.now().microsecondsSinceEpoch;
      BrightonFeedMedia media(String id, {bool slow = false}) =>
          BrightonFeedMedia(
            source: MediaSource(
              key: ResourceKey(
                tenant: 'data-window',
                permissionScope: 'test',
                contentId: '$run-$id',
                assetVersion: 'v1',
              ),
              uri: Uri.parse(sample.url).replace(
                queryParameters: {
                  'tag': 'head-$id-$run',
                  if (slow) 'mode': 'slow_headers',
                },
              ),
              expectedETag: sample.etag,
            ),
            contentLength: sample.contentLength!,
          );
      Future<void> tick([int ms = 20]) async {
        await tester.pump(Duration(milliseconds: ms));
        await Future<void>.delayed(Duration(milliseconds: ms));
      }

      Future<T> frames<T>(Future<T> future) async {
        var done = false;
        final pending = future.whenComplete(() => done = true);
        pending
            .then<void>((_) {}, onError: (Object _, StackTrace _) {})
            .ignore();
        final w = Stopwatch()..start();
        while (!done && w.elapsedMilliseconds < 15000) {
          await tick();
        }
        expect(done, true);
        return pending;
      }

      final report = <String, Object?>{
        'scenario': 'distant_byte_head',
        'platform': Platform.operatingSystem,
        'upstreamHeaderDelayMs': 3000,
        'bytesPerHead': 256 * 1024,
        'passed': false,
      };
      try {
        await playback.open();
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: AnimatedBuilder(
                animation: playback,
                builder: (context, _) => playback.buildVideo(context),
              ),
            ),
          ),
        );
        expect(await frames(playback.select('a', media('a'))), true);
        if (playback is BrightonIOSFeedPlayback) {
          final wait = Stopwatch()..start();
          await playback.snapshot();
          while ((playback.diagnostics['native'] as Map)['mayPrefetchData'] !=
                  true &&
              wait.elapsedMilliseconds < 8000) {
            await tick();
            await playback.snapshot();
          }
        }
        final cancel = Completer<void>();
        expect(await playback.prefetchData(media('b'), cancel.future), true);
        cancel.complete();
        final head = (playback.diagnostics['dataHeads'] as List).single as Map;
        report['headTransfer'] = head;
        if (Platform.isIOS) {
          expect(head['prefetchHttpRequests'], 1);
          expect(head['prefetchUpstreamBytes'], 256 * 1024);
        }
        final warm = Stopwatch()..start();
        expect(
          await frames(playback.select('b', media('b', slow: true))),
          true,
        );
        final warmedMs = warm.elapsedMilliseconds;
        expect(warmedMs, lessThan(1500));
        final start = playback.progress.value.position;
        final progress = Stopwatch()..start();
        while (playback.progress.value.position - start <
                const Duration(milliseconds: 500) &&
            progress.elapsedMilliseconds < 3000) {
          await tick();
        }
        expect(
          playback.progress.value.position - start,
          greaterThanOrEqualTo(const Duration(milliseconds: 500)),
        );
        final cold = Stopwatch()..start();
        expect(
          await frames(playback.select('c', media('c', slow: true))),
          true,
        );
        final coldMs = cold.elapsedMilliseconds;
        expect(coldMs, greaterThanOrEqualTo(2800));
        if (playback is BrightonIOSFeedPlayback) {
          await playback.snapshot();
        }
        if (playback is BrightonAndroidFeedPlayback) {
          await playback.snapshot();
        }
        final native = playback.diagnostics['native'] as Map;
        expect((native['players'] as List).length, lessThanOrEqualTo(3));
        report.addAll({
          'passed': true,
          'warmedMs': warmedMs,
          'coldMs': coldMs,
          'diagnostics': playback.diagnostics,
        });
      } catch (e) {
        report['error'] = e.toString();
        report['diagnostics'] = playback.diagnostics;
        rethrow;
      } finally {
        await playback.close();
        playback.dispose();
        await tester.pumpWidget(const SizedBox());
        report['closed'] = true;
        debugPrintSynchronously(
          'BRIGHTON_DATA_HEAD_JSON=${jsonEncode(report)}',
        );
      }
    },
  );
}
