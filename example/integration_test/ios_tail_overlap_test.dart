import 'dart:convert';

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
    'cold tail metadata overlaps initial head supply without losing playback',
    (tester) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      final sample = decodeVideoSamples(
        const String.fromEnvironment('VIDEO_SAMPLES'),
      ).single;
      final playback = BrightonIOSFeedPlayback();
      final report = <String, Object?>{
        'scenario': 'cold_tail_overlap',
        'passed': false,
      };
      Future<void> tick() async {
        await tester.pump(const Duration(milliseconds: 25));
        await Future<void>.delayed(const Duration(milliseconds: 25));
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
        final select = playback.select(
          'shifted',
          BrightonFeedMedia(
            source: MediaSource(
              key: ResourceKey(
                tenant: 'tail-overlap',
                permissionScope: 'test',
                contentId: '${DateTime.now().microsecondsSinceEpoch}',
                assetVersion: 'v1',
              ),
              uri: Uri.parse(
                sample.url,
              ).replace(queryParameters: {'mode': 'slow_headers'}),
              expectedETag: sample.etag,
            ),
            contentLength: sample.contentLength!,
          ),
        );
        var done = false;
        final result = select.whenComplete(() => done = true);
        result
            .then<void>((_) {}, onError: (Object _, StackTrace _) {})
            .ignore();
        final watch = Stopwatch()..start();
        while (!done && watch.elapsedMilliseconds < 15000) {
          await tick();
        }
        expect(done, true);
        expect(await result, true);
        final readyMs = watch.elapsedMilliseconds;
        final start = playback.progress.value.position;
        while (playback.progress.value.position - start <
                const Duration(milliseconds: 500) &&
            watch.elapsedMilliseconds < readyMs + 5000) {
          await tick();
        }
        expect(
          playback.progress.value.position - start,
          greaterThanOrEqualTo(const Duration(milliseconds: 500)),
        );
        final activation = (playback.diagnostics['events'] as List)
            .cast<Map>()
            .lastWhere((e) => e['type'] == 'activation');
        expect(activation['evidence'], 'cold_texture_buffer_provided');
        expect(activation['ptsMs'] as num, lessThanOrEqualTo(200));
        await playback.snapshot(includeRanges: true);
        final native = playback.diagnostics['native'] as Map;
        expect(
          (native['events'] as List).whereType<Map>().any(
            (event) => event['type'] == 'initial_seek_skipped',
          ),
          true,
        );
        report.addAll({
          'passed': true,
          'readyMs': readyMs,
          'activation': activation,
          'native': playback.diagnostics['native'],
        });
      } finally {
        await tester.pumpWidget(const SizedBox());
        await playback.close();
        playback.dispose();
        report['closed'] = true;
        debugPrintSynchronously(
          'BRIGHTON_TAIL_OVERLAP_JSON=${jsonEncode(report)}',
        );
      }
    },
  );
}
