import 'dart:convert';

import 'package:brighton_native_android/feed_playback.dart';
import 'package:brighton_video_player/brighton_feed.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'public Feed resumes neighbour preparation after current supply recovers',
    (tester) async {
      final sample = decodeVideoSamples(
        const String.fromEnvironment('VIDEO_SAMPLES'),
      ).first;
      final run = DateTime.now().microsecondsSinceEpoch;
      VideoSample item(String name, {String mode = ''}) => VideoSample(
        id: '$name-$run',
        title: name,
        url: Uri.parse(sample.url)
            .replace(
              queryParameters: {
                'tag': '$name-$run',
                if (mode.isNotEmpty) 'mode': mode,
              },
            )
            .toString(),
        etag: sample.etag,
        contentLength: sample.contentLength,
      );
      final items = [item('current', mode: 'startup_stall'), item('neighbour')];
      final playback = BrightonAndroidFeedPlayback();
      final feed = BrightonFeedController<VideoSample>(
        playback: playback,
        itemId: (s) => s.id,
        mediaBuilder: (s) => BrightonFeedMedia(
          source: s.toDemoSource(),
          contentLength: s.contentLength!,
        ),
        loadPage: (r) async => BrightonFeedPage(items: items, hasMore: false),
      );
      final report = <String, Object?>{
        'schema': 1,
        'scenario': 'current_buffer_recovers_neighbour',
        'platform': 'android',
        'upstreamStallMs': 6000,
        'passed': false,
        'physicalDeviceAcceptance': false,
      };
      final clock = Stopwatch()..start();
      Future<void> tick() async {
        await tester.pump(const Duration(milliseconds: 30));
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }

      List<Map> events() =>
          (feed.diagnostics['events'] as List? ?? []).whereType<Map>().toList();
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonFeedView<VideoSample>(
                controller: feed,
                overlayBuilder: (_, item, _) => const SizedBox(),
              ),
            ),
          ),
        );
        while (clock.elapsedMilliseconds < 14000 &&
            !playback.isReady(
              BrightonFeedMedia(
                source: items[1].toDemoSource(),
                contentLength: items[1].contentLength!,
              ),
            )) {
          await tick();
        }
        final elapsed = clock.elapsedMilliseconds;
        expect(feed.index, 0);
        expect(playback.activeItemId, items[0].id);
        expect(
          events().any((row) => row['type'] == 'warm_deferred_current'),
          isTrue,
        );
        expect(
          playback.isReady(
            BrightonFeedMedia(
              source: items[1].toDemoSource(),
              contentLength: items[1].contentLength!,
            ),
          ),
          isTrue,
        );
        expect(
          playback.progress.value.position,
          greaterThanOrEqualTo(const Duration(seconds: 2)),
        );
        await playback.snapshot();
        report.addAll({
          'passed': true,
          'neighbourReadyMs': elapsed,
          'nativePositionMs': playback.progress.value.position.inMilliseconds,
          'diagnostics': feed.diagnostics,
        });
      } finally {
        await feed.close();
        await tester.pumpWidget(const SizedBox());
        feed.dispose();
        report['closed'] = true;
        debugPrintSynchronously(
          'BRIGHTON_PRELOAD_RESUME_JSON=${jsonEncode(report)}',
        );
      }
    },
  );
}
