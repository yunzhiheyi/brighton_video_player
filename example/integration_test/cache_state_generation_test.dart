import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  for (final scenario in [
    'cancel_query',
    'cancel_old_error',
    'current_error',
  ]) {
    testWidgets('single-player cache state $scenario', (t) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      const base = String.fromEnvironment('CACHE_FIXTURE_BASE');
      final origin =
          '$base/02.mp4?group=b55-${DateTime.now().microsecondsSinceEpoch}';
      final adapter = _GateAdapter(scenario);
      final row = <String, Object?>{
        'platform': Platform.operatingSystem,
        'scenario': scenario,
        'passed': false,
      };
      final controller = BrightonVideoController(
        sourceUrl: origin,
        cacheAdapter: adapter,
        autoPlay: true,
        playbackStrategy: BrightonPlaybackStrategy.directOnly,
        enableBackgroundCaching: scenario != 'cancel_query',
        backgroundCacheDelay: Duration.zero,
      );
      Future<void> until(
        Future<bool> Function() ready, {
        int ms = 15000,
      }) async {
        final watch = Stopwatch()..start();
        while (!await ready()) {
          expect(watch.elapsedMilliseconds, lessThan(ms));
          await t.pump();
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      }

      Future<void> drive(Future<void> future) async {
        var done = false;
        final guarded = future.whenComplete(() => done = true);
        guarded.ignore();
        await until(() async => done);
        await guarded;
      }

      Future<void> observe() async {
        final watch = Stopwatch()..start();
        while (watch.elapsedMilliseconds < 350) {
          await t.pump();
          await Future<void>.delayed(const Duration(milliseconds: 25));
        }
      }

      try {
        await BrightonVideoBootstrap.ensureInitialized(
          config: const BrightonVideoCacheConfig(
            segmentSize: 1,
            maxMemoryCacheSize: 4,
            maxStorageCacheSize: 16,
          ),
        );
        await adapter.removeCache(origin);
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 320,
                  height: 560,
                  child: BrightonVideoPlayer(
                    controller: controller,
                    showDebugInfo: true,
                    fullscreenOrientations: const [
                      DeviceOrientation.portraitUp,
                    ],
                    restoreOrientations: const [DeviceOrientation.portraitUp],
                  ),
                ),
              ),
            ),
          ),
        );
        await drive(controller.initialize());
        await drive(controller.play());
        await until(
          () async =>
              (await controller.videoPlayerControllerOrNull!.position)!
                  .inMilliseconds >
              0,
        );
        row['nativeProgressBeforeInjection'] = true;
        if (scenario == 'cancel_query') {
          await drive(controller.refreshCacheState());
          adapter.armQuery = true;
          controller.refreshCacheState().ignore();
        }
        await until(() async => adapter.entered.isCompleted);
        row['stateBeforeCancel'] = controller.cacheStateText;
        if (scenario == 'cancel_query') {
          await controller.cancelBackgroundDownload();
          var freshDone = false;
          final fresh = controller.refreshCacheState().whenComplete(
            () => freshDone = true,
          );
          fresh.ignore();
          await observe();
          row['freshDoneBeforeOldRelease'] = freshDone;
          row['oldReleased'] = adapter.gate.isCompleted;
          row['stateBeforeOldRelease'] = controller.cacheStateText;
          expect(freshDone, true);
          expect(controller.cacheState, BrightonVideoCacheState.notCached);
          adapter.gate.complete();
          await drive(fresh);
        } else {
          if (scenario == 'cancel_old_error') {
            await controller.cancelBackgroundDownload();
            await drive(controller.refreshCacheState());
            expect(controller.cacheState, BrightonVideoCacheState.notCached);
          }
          adapter.gate.complete();
        }
        await observe();
        final expected = scenario == 'current_error'
            ? 'CACHE_ERROR'
            : 'NOT_CACHED';
        row['finalCacheState'] = controller.cacheStateText;
        row['cacheError'] = controller.cacheStateError;
        row['debugUIShowsExpectedState'] = find
            .textContaining('cache: $expected')
            .evaluate()
            .isNotEmpty;
        row['playbackHasError'] = controller.hasError;
        row['nativePositionMs'] =
            (await controller.videoPlayerControllerOrNull!.position)
                ?.inMilliseconds;
        expect(row['finalCacheState'], expected);
        expect(row['debugUIShowsExpectedState'], true);
        expect(controller.hasError, false);
        expect(row['nativePositionMs'] as int, greaterThan(0));
        if (scenario == 'current_error') {
          expect(
            controller.cacheStateError,
            contains('controlled old preparation error'),
          );
        } else {
          expect(controller.cacheStateError, null);
        }
        row['passed'] = true;
      } finally {
        if (!adapter.gate.isCompleted) adapter.gate.complete();
        await t.pumpWidget(const SizedBox());
        await drive(controller.close());
        await adapter.cancelDownloads(origin);
        await adapter.removeCache(origin);
        debugPrintSynchronously('BRIGHTON_CACHE_STATE=${jsonEncode(row)}');
      }
    }, timeout: const Timeout(Duration(minutes: 1)));
  }
}

// Delay real local cache-query completion or inject a late preparation error;
// media still uses the ordinary official native player and original MP4 bytes.
class _GateAdapter extends FlutterVideoCacheAdapter {
  _GateAdapter(this.scenario);
  final String scenario;
  final entered = Completer<void>(), gate = Completer<void>();
  bool held = false;
  bool armQuery = false;
  @override
  Future<bool> isCached(
    String original, {
    Map<String, String>? headers,
    bool checkFull = false,
  }) async {
    final value = await super.isCached(
      original,
      headers: headers,
      checkFull: checkFull,
    );
    if (scenario == 'cancel_query' && armQuery && !held) {
      held = true;
      entered.complete();
      await gate.future;
    }
    return value;
  }

  @override
  Future<void> downloadInBackground(
    String original, {
    Map<String, String>? headers,
  }) async {
    if (!entered.isCompleted) entered.complete();
    await gate.future;
    throw StateError('controlled old preparation error');
  }
}
