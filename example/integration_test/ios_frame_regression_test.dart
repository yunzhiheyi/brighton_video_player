import 'dart:convert';
import 'dart:io';

import 'package:brighton_native_avfoundation/brighton_native_avfoundation.dart'
    as backend;
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_example/feed_demo_page.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('official default backend coexists with the optional plugin', (
    tester,
  ) async {
    final samples = decodeVideoSamples(
      const String.fromEnvironment('VIDEO_SAMPLES'),
    );
    final player = VideoPlayerController.networkUrl(
      Uri.parse(samples.first.url),
    );
    try {
      await player.initialize().timeout(const Duration(seconds: 20));
      await tester.pumpWidget(MaterialApp(home: VideoPlayer(player)));
      await player.play();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await player.pause();
      expect((await player.position)!.inMilliseconds, greaterThan(0));
      await player.seekTo(const Duration(seconds: 2));
      expect((await player.position)!.inMilliseconds, closeTo(2000, 200));
      // The optional native plugin has no player for the official controller.
      expect(
        await BrightonAVFrameSource().arm(
          player,
          const BrightonFrameRequest(
            ticket: 1,
            resourceDigest: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            sessionId: 1,
            generation: 1,
            operationId: 0,
            surfaceGeneration: 1,
          ),
        ),
        isFalse,
      );
    } finally {
      await tester.pumpWidget(const SizedBox());
      await player.dispose();
    }
  });
  testWidgets('iOS native frame evidence route matrix', (tester) async {
    expect(Platform.isIOS, isTrue);
    backend.AVFoundationVideoPlayer.registerWith();
    await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    final samples = decodeVideoSamples(
      const String.fromEnvironment('VIDEO_SAMPLES'),
    );
    expect(samples, hasLength(2));
    final reports = <Map<String, Object?>>[];
    final loader = Mp4RangeLoader(
      transport: DartIoRangeTransport(),
      cache: FileSpanCache(
        Directory('${Directory.systemTemp.path}/brighton-integration-spans'),
      ),
      maxRangeBytes: 256 * 1024,
    );
    final proxy = Mp4LoopbackProxy(loader);
    try {
      for (final route in [
        FeedDemoRoute.direct,
        FeedDemoRoute.rangeProxy,
        FeedDemoRoute.legacyProxy,
      ]) {
        Map<String, Object?>? report;
        await tester.pumpWidget(
          MaterialApp(
            home: FeedDemoPage(
              key: ValueKey(route),
              samples: samples,
              loader: loader,
              proxy: proxy,
              initialRoute: route,
              frameSource: BrightonAVFrameSource(),
              onReport: (r) => report = r,
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('Run checks'));
        await tester.pump(const Duration(milliseconds: 100));
        final clock = Stopwatch()..start();
        while (find.text('Stop checks').evaluate().isNotEmpty &&
            clock.elapsed < const Duration(seconds: 100)) {
          await tester.pump(const Duration(milliseconds: 100));
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(find.text('Stop checks'), findsNothing);
        await tester.tap(find.text('Copy report'));
        await tester.pump(const Duration(milliseconds: 100));
        expect(report, isNotNull);
        reports.add(report!);
        // Save progress before assertions, so failures also leave a report.
        final path =
            '${Directory.systemTemp.path}/brighton-android-frames.json';
        await File(path).writeAsString(jsonEncode({'runs': reports}));
        debugPrint('BRIGHTON_REPORT_PATH=$path');
        // flutter test removes its Android package at teardown. Retain the
        // redacted report in the host log as well as app-local progress.
        debugPrintSynchronously(
          'BRIGHTON_IOS_FRAME_JSON=${jsonEncode(report)}',
        );
        final current = report!['current'] as Map;
        final checks = current['deviceChecks'] as Map;
        expect(checks['passed'], 10, reason: '$route position checks');
        expect(checks['runOutcome'], 'passed');
        final records = checks['records'] as List;
        expect(
          records.every(
            (r) => r['frameObservation'] == 'texture_buffer_provided',
          ),
          isTrue,
          reason:
              '$route requires PTS scheduling observations, not texture claims',
        );
        expect(
          records.every(
            (r) =>
                r['routeAtResult'] ==
                (route == FeedDemoRoute.direct ? 'direct' : 'proxy'),
          ),
          isTrue,
        );
        final frames = (current['nativeFrames'] as Map)['retained'] as List;
        expect(frames, isNotEmpty);
        expect(
          frames.every(
            (r) =>
                r['evidence'] == 'texture_buffer_provided' &&
                r['ptsMs'] != null,
          ),
          isTrue,
        );
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(milliseconds: 300));
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
    } finally {
      await tester.pumpWidget(const SizedBox());
      await proxy.close();
      await loader.close();
    }
  }, timeout: const Timeout(Duration(minutes: 6)));
}
