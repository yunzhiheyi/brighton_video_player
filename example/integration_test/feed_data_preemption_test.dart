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
    'latest choice preempts a distant head while the previous stream is stalled',
    (tester) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      final sample = decodeVideoSamples(
        const String.fromEnvironment('VIDEO_SAMPLES'),
      ).first;
      final run = DateTime.now().microsecondsSinceEpoch;
      final BrightonFeedPlayback playback = Platform.isIOS
          ? BrightonIOSFeedPlayback()
          : BrightonAndroidFeedPlayback();
      final feed = BrightonFeedController<int>(
        playback: playback,
        itemId: (i) => 'item-$i',
        mediaBuilder: (i) => BrightonFeedMedia(
          source: MediaSource(
            key: ResourceKey(
              tenant: 'head-priority',
              permissionScope: 'test',
              contentId: '$run-$i',
              assetVersion: 'v1',
            ),
            uri: Uri.parse(sample.url).replace(
              queryParameters: {
                'tag': 'compete-$run-$i',
                if (i == 0)
                  'mode': Platform.isIOS ? 'water_stall' : 'burst_stall',
                if (i >= 2) 'mode': 'slow_headers',
              },
            ),
            expectedETag: sample.etag,
          ),
          contentLength: sample.contentLength!,
        ),
        loadPage: (r) async =>
            BrightonFeedPage(items: List.generate(5, (i) => i), hasMore: false),
      );
      Future<void> tick([int ms = 20]) async {
        await tester.pump(Duration(milliseconds: ms));
        await Future<void>.delayed(Duration(milliseconds: ms));
      }

      Future<void> until(bool Function() ready, {int limit = 15000}) async {
        final w = Stopwatch()..start();
        while (!ready() && w.elapsedMilliseconds < limit) {
          await tick();
        }
        expect(ready(), true);
      }

      final report = <String, Object?>{
        'scenario': 'data_preemption_with_two_busy_connections',
        'platform': Platform.operatingSystem,
        'passed': false,
      };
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
        await tester.pump();
        await until(() => !feed.switching && playback.activeItemId == 'item-0');
        final statsUrl = Uri.parse(
          sample.url,
        ).replace(path: '/_stats', query: '');
        var requested = false;
        final w = Stopwatch()..start();
        while (!requested && w.elapsedMilliseconds < 2500) {
          final request = await client.getUrl(statsUrl);
          final response = await request.close();
          final stats =
              jsonDecode(await utf8.decoder.bind(response).join()) as Map;
          requested = stats.containsKey('compete-$run-2');
          await tick();
        }
        expect(requested, true);
        final timer = Stopwatch()..start();
        final pages = find.byKey(const ValueKey('brighton-feed-pages'));
        await tester.drag(pages, Offset(0, -tester.getSize(pages).height * .8));
        await tester.pump();
        await until(
          () =>
              feed.index == 1 &&
              !feed.switching &&
              playback.activeItemId == 'item-1',
          limit: 5000,
        );
        expect(feed.playbackError, isNull);
        expect(timer.elapsedMilliseconds, lessThan(1500));
        report.addAll({
          'passed': true,
          'latestReadyMs': timer.elapsedMilliseconds,
          'diagnostics': feed.diagnostics,
        });
      } catch (e) {
        report['error'] = e.toString();
        report['diagnostics'] = feed.diagnostics;
        rethrow;
      } finally {
        client.close(force: true);
        await feed.close();
        feed.dispose();
        await tester.pumpWidget(const SizedBox());
        report['closed'] = true;
        debugPrintSynchronously(
          'BRIGHTON_DATA_PRIORITY_JSON=${jsonEncode(report)}',
        );
      }
    },
  );
}
