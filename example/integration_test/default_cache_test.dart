import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
// Pinned transitive default-cache SDK under test.
// ignore: depend_on_referenced_packages
import 'package:flutter_video_caching/flutter_video_caching.dart' as legacy;
import 'package:video_player/video_player.dart';
// Pinned transitive digest library used only for original-byte diagnostics.
// ignore: depend_on_referenced_packages
import 'package:crypto/crypto.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  if (!const bool.fromEnvironment('CACHE_OPERATIONS') &&
      !const bool.fromEnvironment('CACHE_CANCEL_PREPARATION')) {
    testWidgets('default cache status with ordinary direct playback', (
      t,
    ) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      final sample = decodeVideoSamples(
        const String.fromEnvironment('VIDEO_SAMPLES'),
      ).first;
      const base = String.fromEnvironment('CACHE_FIXTURE_BASE');
      final client = HttpClient();
      Future<Map<String, dynamic>> fixture(String path) async {
        final request = await client.getUrl(Uri.parse('$base$path'));
        final response = await request.close();
        return jsonDecode(await response.transform(utf8.decoder).join())
            as Map<String, dynamic>;
      }

      if (base.isNotEmpty) await fixture('/_cache_control?mode=headslow');
      final row = <String, Object?>{
        'platform': Platform.operatingSystem,
        'passed': false,
      };
      if (base.isNotEmpty) {
        row['fixtureBefore'] = await fixture('/_cache_stats');
      }
      final watch = Stopwatch()..start();
      final controller = BrightonVideoController(
        sourceUrl: base.isEmpty ? sample.url : '$base/02.mp4',
        autoPlay: true,
        playbackStrategy: BrightonPlaybackStrategy.directOnly,
        enableBackgroundCaching: false,
      );
      final states = <Map<String, Object?>>[];
      row['states'] = states;
      String? lastState;
      controller.addListener(() {
        final state =
            '${controller.cacheStateText}/${controller.cacheStateError}';
        if (state != lastState && states.length < 32) {
          lastState = state;
          states.add({
            'elapsedMs': watch.elapsedMilliseconds,
            'state': controller.cacheStateText,
            'error': controller.cacheStateError,
          });
        }
      });
      Future<void> drive(Future<void> future) async {
        var done = false;
        final guarded = future.whenComplete(() => done = true);
        guarded.ignore();
        final w = Stopwatch()..start();
        while (!done && w.elapsedMilliseconds < 25000) {
          await t.pump();
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
        expect(done, true);
        await guarded;
      }

      try {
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
        row['initializeObservedMs'] = watch.elapsedMilliseconds;
        row['playbackHasError'] = controller.hasError;
        if (controller.hasError) {
          row['playbackError'] = controller.technicalErrorMessage;
        }
        expect(controller.hasError, false);
        await drive(controller.refreshCacheState());
        row['cacheState'] = controller.cacheStateText;
        row['cacheError'] = controller.cacheStateError;
        final player = controller.videoPlayerControllerOrNull!;
        row['positionMs'] = (await player.position)?.inMilliseconds;
        if (base.isNotEmpty) {
          row['fixture'] = await fixture('/_cache_stats');
          expect((row['fixture'] as Map)['mode'], 'headslow');
        }
        expect(controller.cacheState, isNot(BrightonVideoCacheState.error));
        row['passed'] = true;
      } finally {
        await t.pumpWidget(const SizedBox());
        await drive(controller.close());
        if (base.isNotEmpty) await fixture('/_cache_control?mode=good');
        client.close(force: true);
        debugPrintSynchronously('BRIGHTON_DEFAULT_CACHE=${jsonEncode(row)}');
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }

  if (const bool.fromEnvironment('CACHE_OPERATIONS')) {
    testWidgets('default MP4 cache operations and offline proxy playback', (
      t,
    ) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      const base = String.fromEnvironment('CACHE_FIXTURE_BASE');
      final origin = '$base/02.mp4';
      final row = <String, Object?>{
        'platform': Platform.operatingSystem,
        'scenario': 'operations',
        'passed': false,
      };
      final client = HttpClient();
      BrightonVideoController? controller;
      StreamSubscription<legacy.DownloadTask>? failureSubscription;
      final failedRanges = <Map<String, Object?>>[];
      final nativeCommands = <Map<String, Object?>>[];
      final hookedChannels = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var holdCompletionPause = false;
      const eofPauseAckHoldMs = int.fromEnvironment('EOF_PAUSE_ACK_HOLD_MS');
      final commandClock = Stopwatch()..start();
      final adapter = FlutterVideoCacheAdapter();
      Future<Map<String, dynamic>> fixture(String path) async {
        final response = await (await client.getUrl(Uri.parse('$base$path')))
            .close();
        return jsonDecode(await response.transform(utf8.decoder).join())
            as Map<String, dynamic>;
      }

      Future<void> until(
        FutureOr<bool> Function() ready, {
        int ms = 25000,
      }) async {
        final watch = Stopwatch()..start();
        while (!await ready()) {
          expect(watch.elapsedMilliseconds, lessThan(ms));
          await t.pump();
          await Future<void>.delayed(const Duration(milliseconds: 30));
        }
      }

      Future<void> drive(Future<void> future) async {
        var done = false;
        final guarded = future.whenComplete(() => done = true);
        guarded.ignore();
        await until(() => done);
        await guarded;
      }

      Future<String> picture() async {
        await t.pump();
        final finder = find
            .ancestor(
              of: find.byType(VideoPlayer),
              matching: find.byType(RepaintBoundary),
            )
            .first;
        final boundary = t.renderObject<RenderRepaintBoundary>(finder);
        final image = await boundary.toImage(pixelRatio: .25);
        try {
          final data = (await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          ))!.buffer.asUint8List();
          var bright = 0;
          for (var i = 0; i < data.length; i += 4) {
            if (data[i] + data[i + 1] + data[i + 2] > 90) bright++;
          }
          expect(bright / (data.length / 4), greaterThan(.05));
          return sha256.convert(data).toString();
        } finally {
          image.dispose();
        }
      }

      Future<bool> nativeAvailable(VideoPlayerController p) async {
        final package = Platform.isAndroid
            ? 'video_player_android'
            : 'video_player_avfoundation';
        final method = Platform.isAndroid
            ? 'getCurrentPosition'
            : 'getPosition';
        // ignore: invalid_use_of_visible_for_testing_member
        final id = p.playerId;
        final reply = await BasicMessageChannel<Object?>(
          'dev.flutter.pigeon.$package.VideoPlayerInstanceApi.$method.$id',
          const StandardMessageCodec(),
        ).send(null);
        return reply is List && reply.length == 1 && reply.first is num;
      }

      try {
        await fixture('/_cache_control?mode=good');
        await BrightonVideoBootstrap.ensureInitialized(
          config: const BrightonVideoCacheConfig(
            segmentSize: 1,
            maxMemoryCacheSize: 4,
            maxStorageCacheSize: 16,
          ),
        );
        failureSubscription = legacy.VideoProxy.downloadManager.stream.listen((
          task,
        ) {
          if (task.url == origin &&
              task.status == legacy.DownloadStatus.FAILED &&
              failedRanges.length < 24) {
            failedRanges.add({
              'start': task.startRange,
              'end': task.endRange,
              'downloadedBytes': task.downloadedBytes,
            });
          }
        });
        await adapter.removeCache(origin);
        final before = await fixture('/_cache_stats');
        expect(await adapter.isCached(origin, checkFull: true), false);
        row['emptyCacheHeadDelta'] =
            (await fixture('/_cache_stats'))['heads'] - before['heads'];
        expect(row['emptyCacheHeadDelta'], 0);
        await adapter.preCache(origin);
        await until(() => adapter.isCached(origin));
        row['prefixCached'] = await adapter.isCached(origin);
        row['fullBeforeBackgroundDownload'] = await adapter.isCached(
          origin,
          checkFull: true,
        );
        expect(row['fullBeforeBackgroundDownload'], false);
        await adapter.downloadInBackground(origin);
        await until(() => adapter.isCached(origin, checkFull: true));
        row['fullCached'] = true;
        row['originRanges'] = (await fixture('/_stats'))['events'];
        await legacy.LruCacheSingleton().memoryClear();
        await fixture('/_cache_control?mode=offline');
        final offlineBefore = await fixture('/_cache_stats');
        row['offlineStatsBefore'] = offlineBefore;
        expect(await adapter.isCached(origin, checkFull: true), true);
        final proxy = await adapter.resolvePlayableUri(
          origin,
          preferProxy: true,
        );
        final request = await client.getUrl(proxy);
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
        final response = await request.close().timeout(
          const Duration(seconds: 10),
        );
        final data = await response
            .fold<BytesBuilder>(
              BytesBuilder(copy: false),
              (b, chunk) => b..add(chunk),
            )
            .timeout(const Duration(seconds: 15));
        final hash = sha256.convert(data.takeBytes()).toString();
        row['offlineProxySHA256'] = hash;
        expect(hash, const String.fromEnvironment('CACHE_EXPECTED_SHA256'));
        controller = BrightonVideoController(
          sourceUrl: origin,
          autoPlay: true,
          cacheAdapter: adapter,
        );
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 320,
                height: 560,
                child: BrightonVideoPlayer(
                  controller: controller,
                  fullscreenOrientations: const [DeviceOrientation.portraitUp],
                  restoreOrientations: const [DeviceOrientation.portraitUp],
                ),
              ),
            ),
          ),
        );
        await drive(controller.initialize());
        expect(controller.hasError, false);
        expect(controller.isUsingLocalProxy, true);
        final player = controller.videoPlayerControllerOrNull!;
        if (eofPauseAckHoldMs > 0) {
          // Forward every command to the real native player. Only delay the
          // EOF pause's acknowledgement, to exercise the SDK completion race.
          // ignore: invalid_use_of_visible_for_testing_member
          final id = player.playerId;
          final package = Platform.isIOS
              ? 'video_player_avfoundation'
              : 'video_player_android';
          for (final command in ['pause', 'seekTo', 'play']) {
            final channel =
                'dev.flutter.pigeon.$package.'
                'VideoPlayerInstanceApi.$command.$id';
            hookedChannels.add(channel);
            messenger.setMockMessageHandler(channel, (message) async {
              final hold = command == 'pause' && holdCompletionPause;
              if (hold) holdCompletionPause = false;
              if (nativeCommands.length < 128) {
                nativeCommands.add({
                  'command': command,
                  'ms': commandClock.elapsedMilliseconds,
                  if (command == 'seekTo' && message != null)
                    'args': const StandardMessageCodec().decodeMessage(message),
                  if (hold) 'ackHoldMs': eofPauseAckHoldMs,
                });
              }
              final reply = await messenger.delegate.send(channel, message);
              if (hold) {
                await Future<void>.delayed(
                  const Duration(milliseconds: eofPauseAckHoldMs),
                );
              }
              return reply;
            });
          }
        }
        await until(() async => (await player.position)!.inMilliseconds > 500);
        row['nativePositiveControl'] = await nativeAvailable(player);
        expect(row['nativePositiveControl'], true);
        row['firstVideoRaster'] = await picture();
        await drive(controller.pause());
        final target = controller.duration * .75;
        await drive(controller.seekTo(target));
        await drive(controller.play());
        await until(
          () async =>
              (await player.position)! >
              target + const Duration(milliseconds: 500),
        );
        row['seekVideoRaster'] = await picture();
        expect(row['seekVideoRaster'], isNot(row['firstVideoRaster']));
        holdCompletionPause = eofPauseAckHoldMs > 0;
        await until(() => controller!.isCompleted);
        row['beforeReplay'] = {
          'positionMs': player.value.position.inMilliseconds,
          'durationMs': player.value.duration.inMilliseconds,
          'playing': player.value.isPlaying,
          'buffering': player.value.isBuffering,
          'completed': player.value.isCompleted,
          'requestedPlaying': controller.isPlayRequested,
        };
        await drive(controller.play());
        try {
          await until(
            () async =>
                (await player.position)!.inMilliseconds > 1200 &&
                (await player.position)! < player.value.duration * .5 &&
                !controller!.isCompleted,
          );
          final replayStart = (await player.position)!;
          row['replayVideoRaster'] = await picture();
          await until(
            () async =>
                (await player.position)! >
                    replayStart + const Duration(milliseconds: 500) &&
                (await player.position)! < player.value.duration * .5 &&
                !controller!.isCompleted,
          );
          row['replayLaterRaster'] = await picture();
          expect(row['replayLaterRaster'], isNot(row['replayVideoRaster']));
        } catch (_) {
          row['replayFailureState'] = {
            'nativePositionMs': (await player.position)?.inMilliseconds,
            'playing': player.value.isPlaying,
            'buffering': player.value.isBuffering,
            'completed': player.value.isCompleted,
            'requestedPlaying': controller.isPlayRequested,
            'playbackError': controller.technicalErrorMessage,
          };
          rethrow;
        }
        row['EOFReplay'] = true;
        if (eofPauseAckHoldMs > 0) {
          expect(nativeCommands.any((c) => c.containsKey('ackHoldMs')), true);
        }
        await drive(controller.refreshCacheState());
        expect(controller.cacheState, BrightonVideoCacheState.fullCached);
        row['offlineControllerCacheState'] = controller.cacheStateText;
        await t.pumpWidget(const SizedBox());
        await drive(controller.close());
        row['oldNativeIDAvailableAfterClose'] = await nativeAvailable(player);
        expect(row['oldNativeIDAvailableAfterClose'], false);
        final after = await fixture('/_cache_stats');
        expect(after['mode'], 'offline');
        row['offlineHeadDelta'] = after['heads'] - offlineBefore['heads'];
        row['offlineGetDelta'] = after['gets'] - offlineBefore['gets'];
        expect(row['offlineHeadDelta'], 0);
        expect(row['offlineGetDelta'], 0);
        await adapter.removeCache(origin);
        expect(await adapter.isCached(origin, checkFull: true), false);
        expect(adapter.hasFullCacheHint(origin), false);
        row['removeCache'] = true;
        row['passed'] = true;
      } finally {
        await failureSubscription?.cancel();
        row['failedRanges'] = failedRanges;
        await t.pumpWidget(const SizedBox());
        if (controller != null) await drive(controller.close());
        for (final channel in hookedChannels) {
          messenger.setMockMessageHandler(channel, null);
        }
        row['nativeCommands'] = nativeCommands;
        row['downloadTasksAtClose'] = legacy.VideoProxy.downloadManager.allTasks
            .map(
              (task) => {
                'start': task.startRange,
                'end': task.endRange,
                'status': task.status.name,
                'downloadedBytes': task.downloadedBytes,
                'retryTimes': task.retryTimes,
              },
            )
            .toList();
        row['fixtureAtClose'] = await fixture('/_cache_stats');
        row['cacheIndexAtClose'] = legacy.LruCacheSingleton()
            .storageMap()
            .length;
        legacy.VideoProxy.downloadManager.cancelAllTask();
        await fixture('/_cache_control?mode=good');
        client.close(force: true);
        debugPrintSynchronously('BRIGHTON_DEFAULT_CACHE=${jsonEncode(row)}');
      }
    }, timeout: const Timeout(Duration(minutes: 3)));
  }

  if (const bool.fromEnvironment('CACHE_CANCEL_PREPARATION')) {
    for (final background in [false, true]) {
      testWidgets(
        'cancel pending MP4 ${background ? 'download' : 'precache'} HEAD',
        (t) async {
          await SystemChrome.setPreferredOrientations([
            DeviceOrientation.portraitUp,
          ]);
          const base = String.fromEnvironment('CACHE_FIXTURE_BASE');
          final origin = '$base/02.mp4';
          final client = HttpClient();
          final adapter = FlutterVideoCacheAdapter();
          final row = <String, Object?>{
            'platform': Platform.operatingSystem,
            'scenario': background
                ? 'cancel_download_head'
                : 'cancel_precache_head',
            'passed': false,
          };
          Future<Map<String, dynamic>> fixture(String path) async {
            final response = await (await client.getUrl(
              Uri.parse('$base$path'),
            )).close();
            return jsonDecode(await response.transform(utf8.decoder).join())
                as Map<String, dynamic>;
          }

          Future<void> until(
            Future<bool> Function() ready, {
            int ms = 7000,
          }) async {
            final watch = Stopwatch()..start();
            while (!await ready()) {
              expect(watch.elapsedMilliseconds, lessThan(ms));
              await t.pump();
              await Future<void>.delayed(const Duration(milliseconds: 30));
            }
          }

          Future<void>? pending;
          try {
            await BrightonVideoBootstrap.ensureInitialized(
              config: const BrightonVideoCacheConfig(
                segmentSize: 1,
                maxMemoryCacheSize: 4,
                maxStorageCacheSize: 16,
              ),
            );
            await adapter.cancelDownloads(origin);
            await adapter.removeCache(origin);
            await until(
              () async => (await fixture('/_cache_stats'))['activeHeads'] == 0,
            );
            await fixture('/_cache_control?mode=headslow');
            final before = await fixture('/_cache_stats');
            pending = background
                ? adapter.downloadInBackground(origin)
                : adapter.preCache(origin, downloadNow: false);
            var done = false;
            final guarded = pending.whenComplete(() => done = true);
            guarded.ignore();
            await until(
              () async => (await fixture('/_cache_stats'))['activeHeads'] > 0,
            );
            row['blockedHead'] = await fixture('/_cache_stats');
            final watch = Stopwatch()..start();
            await FlutterVideoCacheAdapter().cancelDownloads(origin);
            await until(() async => done);
            await guarded;
            row['cancelToPreparationDoneMs'] = watch.elapsedMilliseconds;
            row['headAtPreparationDone'] = await fixture('/_cache_stats');
            const requireHeadAbort = bool.fromEnvironment(
              'CACHE_REQUIRE_HEAD_ABORT',
            );
            await until(
              () async => (await fixture('/_cache_stats'))['activeHeads'] == 0,
              ms: requireHeadAbort ? 1500 : 7000,
            );
            row['cancelToHeadClosedObservedMs'] = watch.elapsedMilliseconds;
            row['headAtClosedObservation'] = await fixture('/_cache_stats');
            if (requireHeadAbort) {
              expect(
                (row['headAtClosedObservation'] as Map)['mode'],
                'headslow',
              );
              expect(
                (row['headAtClosedObservation'] as Map)['cancelledHeads'] -
                    (before['cancelledHeads'] as int),
                1,
              );
            }
            await Future<void>.delayed(const Duration(milliseconds: 350));
            await t.pump();
            final after = await fixture('/_cache_stats');
            row['lateTasks'] = legacy.VideoProxy.downloadManager.allTasks
                .where((task) => task.url == origin)
                .map(
                  (task) => {
                    'start': task.startRange,
                    'end': task.endRange,
                    'status': task.status.name,
                  },
                )
                .toList();
            row['getDeltaAfterCancellation'] = after['gets'] - before['gets'];
            row['headDelta'] = after['heads'] - before['heads'];
            final metadataKey = legacy.DownloadTask(
              uri: Uri.parse(origin),
              startRange: 0,
              endRange: 1,
            ).matchUrl;
            row['lateMetadata'] = legacy.LruCacheSingleton()
                .storageMap()
                .containsKey(metadataKey);
            expect(row['headDelta'], 1);
            expect(row['getDeltaAfterCancellation'], 0);
            expect(row['lateTasks'], isEmpty);
            expect(row['lateMetadata'], false);
            expect(row['cancelToPreparationDoneMs'] as int, lessThan(1500));
            // A later explicit request for the same URL must still be accepted.
            await fixture('/_cache_control?mode=good');
            await adapter.preCache(origin, downloadNow: false);
            await until(
              () async =>
                  legacy.VideoProxy.downloadManager.allTasks
                      .where((task) => task.url == origin)
                      .length ==
                  2,
            );
            row['restartQueuedTasks'] = 2;
            row['passed'] = true;
          } finally {
            await fixture('/_cache_control?mode=good');
            if (pending != null) await pending;
            await adapter.cancelDownloads(origin);
            await adapter.removeCache(origin);
            row['fixtureAtClose'] = await fixture('/_cache_stats');
            client.close(force: true);
            debugPrintSynchronously(
              'BRIGHTON_DEFAULT_CACHE=${jsonEncode(row)}',
            );
          }
        },
        timeout: const Timeout(Duration(minutes: 1)),
      );
    }
  }
}
