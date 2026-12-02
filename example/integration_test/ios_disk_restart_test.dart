import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:brighton_native_avfoundation/brighton_native_avfoundation.dart'
    as backend;
import 'package:brighton_native_avfoundation/feed_playback.dart';
import 'package:brighton_native_avfoundation/range_cache.dart';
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
    'persistent fragments survive a new app process and expired request URL',
    (tester) async {
      backend.AVFoundationVideoPlayer.registerWith();
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      const restore = bool.fromEnvironment('DISK_RESTORE');
      const caseId = String.fromEnvironment('DISK_RESTART_CASE');
      expect(caseId, isNotEmpty);
      final samples = decodeVideoSamples(
        const String.fromEnvironment('VIDEO_SAMPLES'),
      );
      final report = <String, Object?>{
        'scenario': 'ios_disk_restart',
        'restore': restore,
        'caseId': caseId,
        'pid': pid,
        'passed': false,
      };
      MediaSource source(int i, {String scope = 'authorized', String? etag}) =>
          MediaSource(
            key: ResourceKey(
              tenant: 'disk-restart',
              permissionScope: scope,
              contentId: '$caseId-$i',
              assetVersion: 'v1',
            ),
            uri: Uri.parse(samples[i].url),
            expectedETag: etag ?? samples[i].etag,
            requestExpiresAt: restore
                ? DateTime.now().subtract(const Duration(seconds: 10))
                : null,
          );
      final playback = BrightonIOSFeedPlayback();
      final rows = <Map<String, Object?>>[];
      Future<void> tick() async {
        await tester.pump(const Duration(milliseconds: 25));
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }

      Future<T> frames<T>(Future<T> task) async {
        var done = false;
        final future = task.whenComplete(() => done = true);
        future
            .then<void>((_) {}, onError: (Object _, StackTrace _) {})
            .ignore();
        final watch = Stopwatch()..start();
        while (!done && watch.elapsedMilliseconds < 15000) {
          await tick();
        }
        expect(done, true);
        return future;
      }

      try {
        if (restore) {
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
        }
        for (var i = 0; i < samples.length; i++) {
          final lease = await BrightonIOSRangeCache().register(
            source(i),
            contentLength: samples[i].contentLength!,
          );
          try {
            final before = (await lease.stats()).toJson();
            if (restore) {
              expect(before['diskReadBytes'], 0);
              expect(before['memoryCachedBytes'], 0);
              expect(before['diskCachedBytes'], samples[i].contentLength);
            }
            final watch = Stopwatch()..start();
            int? readyMs;
            if (!restore) {
              for (
                var offset = 0;
                offset < samples[i].contentLength!;
                offset += 256 * 1024
              ) {
                await lease
                    .prefetch(
                      offset: offset,
                      length: math.min(
                        256 * 1024,
                        samples[i].contentLength! - offset,
                      ),
                    )
                    .done;
              }
            }
            if (restore) {
              expect(
                await frames(
                  playback.select(
                    '$i',
                    BrightonFeedMedia(
                      source: source(i),
                      contentLength: samples[i].contentLength!,
                    ),
                  ),
                ),
                true,
              );
              readyMs = watch.elapsedMilliseconds;
              final start = playback.progress.value.position;
              final wait = Stopwatch()..start();
              while (playback.progress.value.position - start <
                      const Duration(milliseconds: 500) &&
                  wait.elapsedMilliseconds < 5000) {
                await tick();
              }
              expect(
                playback.progress.value.position - start,
                greaterThanOrEqualTo(const Duration(milliseconds: 500)),
              );
            }
            if (restore) {
              await playback.snapshot();
            }
            final stats = (await lease.stats()).toJson();
            expect(stats['cacheScope'], 'memory_and_disk');
            expect(stats['diskCachedBytes'], samples[i].contentLength);
            if (restore) {
              expect(stats['prefetchUpstreamBytes'], 0);
              expect(stats['playbackUpstreamBytes'], 0);
              expect(stats['memoryCachedBytes'] as int, greaterThan(0));
              expect(stats['prefetchCachedBytes'], 0);
            }
            rows.add({
              'readyMs': readyMs,
              'before': before,
              if (restore) 'native': playback.diagnostics['native'],
              'index': i,
              'elapsedMs': watch.elapsedMilliseconds,
              'stats': stats,
            });
          } finally {
            await lease.release();
          }
        }
        if (restore) {
          for (final changed in [
            source(0, scope: 'other'),
            source(0, etag: '"new-version"'),
          ]) {
            final lease = await BrightonIOSRangeCache().register(
              changed,
              contentLength: samples.first.contentLength!,
            );
            try {
              await expectLater(
                lease.prefetch(length: 65536).done,
                throwsStateError,
              );
            } finally {
              await lease.release();
            }
          }
        }
        report.addAll({
          'passed': true,
          'rows': rows,
          'native': restore ? playback.diagnostics['native'] : null,
        });
      } finally {
        await tester.pumpWidget(const SizedBox());
        await playback.close();
        playback.dispose();
        report['closed'] = true;
        debugPrintSynchronously(
          'BRIGHTON_DISK_RESTART_JSON=${jsonEncode(report)}',
        );
      }
    },
  );
}
