import 'dart:convert';
import 'dart:io';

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
    'data prefetch stops below low water and resumes only after high water',
    (tester) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      final sample = decodeVideoSamples(
        const String.fromEnvironment('VIDEO_SAMPLES'),
      ).first;
      final run = DateTime.now().microsecondsSinceEpoch;
      final playback = BrightonIOSFeedPlayback();
      final feed = BrightonFeedController<int>(
        playback: playback,
        itemId: (i) => '$i',
        mediaBuilder: (i) => BrightonFeedMedia(
          source: MediaSource(
            key: ResourceKey(
              tenant: 'watermarks',
              permissionScope: 'allowed',
              contentId: '$run-$i',
              assetVersion: 'v1',
            ),
            uri: Uri.parse(sample.url).replace(
              queryParameters: {
                'tag': 'water-$run-$i',
                if (i == 0) 'mode': 'water_stall',
                if (i >= 2) 'mode': 'water_slow_headers',
              },
            ),
            expectedETag: sample.etag,
          ),
          contentLength: sample.contentLength!,
        ),
        loadPage: (_) async =>
            BrightonFeedPage(items: List.generate(5, (i) => i), hasMore: false),
      );
      final report = <String, Object?>{
        'scenario': 'ios_buffer_watermarks',
        'passed': false,
      };
      final observations = <Map<String, Object?>>[];
      final client = HttpClient();
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonFeedView<int>(
                controller: feed,
                overlayBuilder: (_, i, _) => Text('$i'),
              ),
            ),
          ),
        );
        final watch = Stopwatch()..start();
        var sawHigh = false, sawLow = false, resumed = false;
        int? highAt, lowAt;
        while (watch.elapsedMilliseconds < 18000 && !resumed) {
          await tester.pump(const Duration(milliseconds: 50));
          await Future<void>.delayed(const Duration(milliseconds: 50));
          if (playback.activeItemId != '0') continue;
          await playback.snapshot();
          final state = playback.diagnostics['native'] as Map;
          final water = state['dataBuffer'] as Map;
          final request = await client.getUrl(
            Uri.parse(sample.url).replace(path: '/_stats', query: ''),
          );
          final response = await request.close();
          final counts =
              jsonDecode(await utf8.decoder.bind(response).join()) as Map;
          final distant = counts['water-$run-2'] as int? ?? 0;
          final allow = water['allowed'] == true;
          if (allow && distant > 0) {
            sawHigh = true;
            highAt ??= watch.elapsedMilliseconds;
          }
          if (sawHigh &&
              !allow &&
              (water['bufferedAheadMs'] as num) < (water['lowMs'] as num) &&
              (feed.diagnostics['dataPreload'] as Map)['busy'] == false) {
            sawLow = true;
            lowAt ??= watch.elapsedMilliseconds;
          }
          if (sawLow && allow && distant >= 2) resumed = true;
          observations.add({
            'ms': watch.elapsedMilliseconds,
            'water': water,
            'distantRequests': distant,
            'data': feed.diagnostics['dataPreload'],
          });
        }
        expect(sawHigh, true);
        expect(sawLow, true);
        expect(resumed, true);
        expect(lowAt! - highAt!, lessThan(4900));
        expect(feed.playbackError, isNull);
        report.addAll({
          'passed': true,
          'sawHigh': sawHigh,
          'sawLow': sawLow,
          'cancelAfterHighMs': lowAt - highAt,
          'resumed': resumed,
          'observations': observations,
          'native': playback.diagnostics['native'],
        });
      } catch (e) {
        report.addAll({
          'error': e.toString(),
          'observations': observations,
          'diagnostics': feed.diagnostics,
        });
        rethrow;
      } finally {
        client.close(force: true);
        await tester.pumpWidget(const SizedBox());
        await feed.close();
        feed.dispose();
        report['closed'] = true;
        debugPrintSynchronously(
          'BRIGHTON_WATERMARKS_JSON=${jsonEncode(report)}',
        );
      }
    },
  );
}
