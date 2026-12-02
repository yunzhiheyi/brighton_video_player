import 'dart:convert';
import 'dart:io';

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
    'tail metadata avoids initialization wait and six-second cold headers remain cancellable',
    (tester) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      final samples = decodeVideoSamples(
        const String.fromEnvironment('VIDEO_SAMPLES'),
      );
      final fast = samples.firstWhere((s) => s.id == 'faststart.mp4');
      final tail = samples.firstWhere((s) => s.id == 'tail-moov.mp4');
      final run = DateTime.now().microsecondsSinceEpoch;
      final playback = BrightonIOSFeedPlayback();
      final report = <String, Object?>{
        'scenario': 'ios_bootstrap_supply',
        'passed': false,
      };
      final leases = <BrightonIOSRangeLease>[];
      MediaSource source(
        String id,
        VideoSample sample, {
        String? mode,
        bool expired = false,
      }) => MediaSource(
        key: ResourceKey(
          tenant: 'bootstrap',
          permissionScope: 'test',
          contentId: '$run-$id',
          assetVersion: 'v1',
        ),
        uri: Uri.parse(sample.url).replace(
          queryParameters: {'tag': 'bootstrap-$run-$id', 'mode': ?mode},
        ),
        expectedETag: sample.etag,
        requestExpiresAt: expired
            ? DateTime.now().subtract(const Duration(seconds: 1))
            : null,
      );
      Future<BrightonIOSRangeLease> lease(
        String id,
        VideoSample sample, {
        String? mode,
      }) async {
        final value = await BrightonIOSRangeCache().register(
          source(id, sample, mode: mode),
          contentLength: sample.contentLength!,
        );
        leases.add(value);
        return value;
      }

      Future<void> tick([int ms = 25]) async {
        await tester.pump(Duration(milliseconds: ms));
        await Future<void>.delayed(Duration(milliseconds: ms));
      }

      Future<T> frames<T>(Future<T> action) async {
        var done = false;
        final task = action.whenComplete(() => done = true);
        task.then<void>((_) {}, onError: (Object _, StackTrace _) {}).ignore();
        final watch = Stopwatch()..start();
        while (!done && watch.elapsedMilliseconds < 18000) {
          await tick();
        }
        expect(done, true);
        return task;
      }

      Future<int> select(
        String id,
        VideoSample sample, {
        String? mode,
        bool expired = false,
      }) async {
        final watch = Stopwatch()..start();
        expect(
          await frames(
            playback.select(
              id,
              BrightonFeedMedia(
                source: source(id, sample, mode: mode, expired: expired),
                contentLength: sample.contentLength!,
              ),
            ),
          ),
          true,
        );
        final ready = watch.elapsedMilliseconds;
        final start = playback.progress.value.position;
        while (playback.progress.value.position - start <
                const Duration(milliseconds: 500) &&
            watch.elapsedMilliseconds < ready + 5000) {
          await tick();
        }
        expect(
          playback.progress.value.position - start,
          greaterThanOrEqualTo(const Duration(milliseconds: 500)),
        );
        await playback.snapshot();
        return ready;
      }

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
        await select('warm-codec', fast);
        final headOnly = await lease('head-only', tail, mode: 'metadata_delay');
        await headOnly.prefetch().done;
        final slowMs = await select('head-only', tail, mode: 'metadata_delay');
        expect(slowMs, greaterThanOrEqualTo(1100));
        final bootstrap = await lease('metadata', tail, mode: 'metadata_delay');
        await bootstrap.prefetch(includeMetadata: true).done;
        final warmed = (await bootstrap.stats()).toJson();
        expect(warmed['prefetchUpstreamBytes'] as int, greaterThan(256 * 1024));
        expect(
          warmed['prefetchUpstreamBytes'] as int,
          lessThanOrEqualTo(512 * 1024),
        );
        // All missing bytes now have a three-second header delay. Initialization
        // must use the prepared head + metadata rather than a new metadata GET.
        final warmMs = await select('metadata', tail, mode: 'slow_headers');
        expect(warmMs, lessThan(750));
        report.addAll({
          'headOnlyMs': slowMs,
          'metadataReadyMs': warmMs,
          'prefetch': warmed,
        });

        final slowHeaders = await select(
          'cold-headers',
          fast,
          mode: 'cold_headers',
        );
        expect(slowHeaders, greaterThanOrEqualTo(5800));
        expect(slowHeaders, lessThan(11000));
        report['coldHeadersMs'] = slowHeaders;

        final superseded = playback.select(
          'superseded',
          BrightonFeedMedia(
            source: source('superseded', fast, mode: 'cold_headers'),
            contentLength: fast.contentLength!,
          ),
        );
        superseded
            .then<void>((_) {}, onError: (Object _, StackTrace _) {})
            .ignore();
        await tick(300);
        final latest = await select('metadata', tail, mode: 'slow_headers');
        expect(latest, lessThan(750));
        expect(await frames(superseded.catchError((_) => false)), false);
        report['slowHeaderPreemptMs'] = latest;

        final canceled = await lease('cancel', tail, mode: 'metadata_delay');
        final task = canceled.prefetch(includeMetadata: true);
        final client = HttpClient();
        try {
          final wait = Stopwatch()..start();
          var count = 0;
          while (count < 2 && wait.elapsedMilliseconds < 2500) {
            final request = await client.getUrl(
              Uri.parse(tail.url).replace(path: '/_stats', query: ''),
            );
            final response = await request.close();
            final counts =
                jsonDecode(await utf8.decoder.bind(response).join()) as Map;
            count = counts['bootstrap-$run-cancel'] as int? ?? 0;
            await tick();
          }
          expect(count, greaterThanOrEqualTo(2));
          await task.cancel();
          await expectLater(task.done, throwsStateError);
          final stats = await canceled.stats();
          expect(stats.cachedBytes, 256 * 1024);
          report['cancelRetainedBytes'] = stats.cachedBytes;
        } finally {
          client.close(force: true);
        }
        report.addAll({
          'passed': true,
          'events': playback.diagnostics['events'],
          'native': playback.diagnostics['native'],
        });
      } catch (error) {
        report.addAll({
          'error': error.toString(),
          'diagnostics': playback.diagnostics,
        });
        rethrow;
      } finally {
        await tester.pumpWidget(const SizedBox());
        await playback.close();
        playback.dispose();
        for (final item in leases) {
          await item.release();
        }
        report['closed'] = true;
        debugPrintSynchronously(
          'BRIGHTON_BOOTSTRAP_JSON=${jsonEncode(report)}',
        );
      }
    },
  );
}
