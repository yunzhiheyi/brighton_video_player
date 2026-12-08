import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:brighton_native_avfoundation/brighton_native_avfoundation.dart'
    as backend;
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_native_avfoundation/range_cache.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:brighton_video_player_example/main.dart' as app;
import 'package:brighton_video_player_example/ios_range_demo_page.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final run = DateTime.now().millisecondsSinceEpoch.toString();
  final report = <String, Object?>{
    'schema': 1,
    'route': 'ios_resource_loader_preroll',
    'visibleFrameAcceptance': 'not_evaluated',
    'physicalDeviceAcceptance': false,
  };
  late List<VideoSample> samples;
  setUpAll(() async {
    expect(Platform.isIOS, isTrue);
    backend.AVFoundationVideoPlayer.registerWith();
    await SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]);
    samples = decodeVideoSamples(const String.fromEnvironment('VIDEO_SAMPLES'));
    expect(samples, hasLength(2));
    expect(
      samples.every((s) => s.etag != null && s.contentLength != null),
      isTrue,
    );
  });
  void save() =>
      debugPrintSynchronously('BRIGHTON_IOS_RANGE_JSON=${jsonEncode(report)}');
  MediaSource descriptor(
    VideoSample sample,
    String group, {
    String? mode,
    bool expiredUrl = false,
    String scope = 'authorized',
    String? etag,
    DateTime? access,
  }) {
    return MediaSource(
      key: ResourceKey(
        tenant: 'ios-range-integration-$run',
        permissionScope: scope,
        contentId: '$group-${sample.id}',
        assetVersion: 'fixture-v1',
      ),
      uri: Uri.parse(sample.url).replace(
        queryParameters: {
          'tag': '$group-$run',
          'signature': expiredUrl ? 'renewed' : 'original',
          'mode': ?mode,
        },
      ),
      expectedETag: etag ?? sample.etag,
      requestExpiresAt: expiredUrl
          ? DateTime.now().subtract(const Duration(seconds: 1))
          : null,
      accessExpiresAt: access,
    );
  }

  Future<BrightonIOSRangeLease> register(
    VideoSample sample,
    MediaSource source,
  ) => BrightonIOSRangeCache().register(
    source,
    contentLength: sample.contentLength!,
  );
  BrightonVideoController player(BrightonIOSRangeLease lease) =>
      BrightonVideoController(
        sourceUrl: lease.playbackUri.toString(),
        playbackStrategy: BrightonPlaybackStrategy.directOnly,
        viewType: VideoViewType.textureView,
        enableBackgroundCaching: false,
        cacheAdapter: BrightonIOSVideoCacheAdapter(lease),
        frameBinding: BrightonFrameBinding(
          source: BrightonAVFrameSource(),
          resourceDigest: lease.source.key.digest,
        ),
      )..setFrameOutputActive(true);
  Future<void> waitFor(
    WidgetTester tester,
    bool Function() condition, {
    int seconds = 10,
  }) async {
    // Reflect button state changes before evaluating completion predicates.
    await tester.pump(const Duration(milliseconds: 50));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final watch = Stopwatch()..start();
    while (!condition() && watch.elapsed < Duration(seconds: seconds)) {
      await tester.pump(const Duration(milliseconds: 50));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(condition(), isTrue);
  }

  Future<void> mount(
    WidgetTester tester,
    BrightonVideoController controller,
  ) async {
    await controller.initialize();
    await tester.pumpWidget(
      MaterialApp(home: VideoPlayer(controller.videoPlayerControllerOrNull!)),
    );
    await controller.play();
  }

  Future<Map<String, Object?>> playback(
    WidgetTester tester,
    BrightonIOSRangeLease lease,
  ) async {
    final controller = player(lease);
    final frames = <BrightonOutputFrame>[];
    final subscription = controller.outputFrames.listen(frames.add);
    try {
      await mount(tester, controller);
      await waitFor(
        tester,
        () => controller.position > const Duration(milliseconds: 100),
      );
      await controller.pause();
      final positions = <int>[];
      final wrongBinding = await BrightonAVFrameSource().arm(
        controller.videoPlayerControllerOrNull!,
        const BrightonFrameRequest(
          ticket: 999999,
          resourceDigest:
              'ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff',
          sessionId: 1,
          generation: 1,
          operationId: 1,
          surfaceGeneration: 1,
        ),
      );
      expect(wrongBinding, isFalse);
      final seekFrames = <Map<String, Object?>>[];
      final preparations = <Map<String, Object?>>[];
      for (final seconds in [2, 6]) {
        final target = Duration(seconds: seconds);
        await controller.seekTo(target);
        await waitFor(
          tester,
          () => controller.lastOutputFrame?.target == target,
        );
        final frame = controller.lastOutputFrame!;
        expect(frame.evidence, BrightonFrameEvidence.textureBufferProvided);
        expect(
          (frame.pts! - target).abs().inMilliseconds,
          lessThanOrEqualTo(200),
        );
        final position =
            (await controller.videoPlayerControllerOrNull!.position)!;
        expect(
          (position - target).abs().inMilliseconds,
          lessThanOrEqualTo(200),
        );
        positions.add(position.inMilliseconds);
        seekFrames.add(frame.toJson());
        final preparation = await BrightonIOSPreroll()
            .prepare(
              controller.videoPlayerControllerOrNull!,
              lease: lease,
              target: target,
            )
            .done;
        expect(preparation['outcome'], 'ready');
        expect(preparation['evidence'], 'preroll_prepared_not_output');
        expect(preparation.containsKey('ptsMs'), isFalse);
        expect(controller.isPlaying, isFalse);
        expect(
          (await BrightonIOSPreroll().current(
            controller.videoPlayerControllerOrNull!,
          ))?['ticket'],
          preparation['ticket'],
        );
        preparations.add(preparation);
      }
      // Also cross the object's end using the expired URL, so an EOF cache
      // metadata gap cannot hide behind the two paused seek checks.
      await controller.play();
      await waitFor(
        tester,
        () => controller.videoPlayerControllerOrNull!.value.isCompleted,
      );
      expect(controller.hasError, isFalse);
      expect(
        await BrightonIOSPreroll().current(
          controller.videoPlayerControllerOrNull!,
        ),
        isNull,
      );
      return {
        'nativeSeekPositionsMs': positions,
        'ptsObservations': 2,
        'seekFrames': seekFrames,
        'completedFromCache': true,
        'wrongFrameBindingRejected': true,
        'preparations': preparations,
        'retainedByEvidence': {
          for (final evidence in BrightonFrameEvidence.values)
            evidence.wireName: frames
                .where((f) => f.evidence == evidence)
                .length,
        },
      };
    } finally {
      await tester.pumpWidget(const SizedBox());
      await controller.close();
      await subscription.cancel();
    }
  }

  Future<int> requests(VideoSample sample, String group) async {
    final client = HttpClient();
    try {
      final uri = Uri.parse(sample.url).replace(path: '/_stats', query: '');
      final response = await (await client.getUrl(uri)).close();
      final values =
          jsonDecode(await utf8.decoder.bind(response).join()) as Map;
      return (values['$group-$run'] as int?) ?? 0;
    } finally {
      client.close(force: true);
    }
  }

  testWidgets(
    'cold native playback consumes incrementally before full cache coverage',
    (tester) async {
      final sample = samples.first;
      final lease = await register(
        sample,
        descriptor(sample, 'cold', mode: 'slow'),
      );
      final controller = player(lease);
      try {
        expect((await lease.stats()).cachedBytes, 0);
        await mount(tester, controller);
        await waitFor(
          tester,
          () => controller.lastOutputFrame != null,
          seconds: 20,
        );
        final stats = await lease.stats();
        expect(stats.playbackUpstreamBytes, greaterThan(0));
        expect(stats.playbackUpstreamBytes, lessThan(stats.totalBytes));
        expect(stats.cachedBytes, lessThan(stats.totalBytes));
        report['coldStreaming'] = {
          'stats': stats.toJson(),
          'firstTexturePtsMs':
              controller.lastOutputFrame!.pts!.inMicroseconds / 1000,
          'firstOutputFrame': controller.lastOutputFrame!.toJson(),
          'fullObjectNotRequired': true,
        };
        save();
      } finally {
        await tester.pumpWidget(const SizedBox());
        await controller.close();
        await lease.release();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  testWidgets(
    'gateway text range requires a verified MP4 prefix and cannot cross scope',
    (tester) async {
      final sample = samples.first;
      final unverified = await register(
        sample,
        descriptor(sample, 'mime-unverified', mode: 'range_text'),
      );
      final trusted = await register(
        sample,
        descriptor(sample, 'mime-trusted', mode: 'range_text'),
      );
      final otherScope = await register(
        sample,
        descriptor(sample, 'mime-trusted', mode: 'range_text', scope: 'other'),
      );
      final corrupt = await register(
        sample,
        descriptor(sample, 'mime-corrupt', mode: 'wrong_prefix'),
      );
      try {
        await expectLater(
          unverified.prefetch(offset: 65536, length: 65536).done,
          throwsStateError,
        );
        expect((await unverified.stats()).cachedBytes, 0);
        await trusted.prefetch(length: 65536).done;
        await trusted.prefetch(offset: 65536, length: 65536).done;
        final accepted = await trusted.stats();
        expect(accepted.cachedBytes, 131072);
        expect(accepted.prefetchUpstreamBytes, 131072);
        expect(accepted.toJson()['rangeMimeOverrides'], 1);
        await expectLater(
          otherScope.prefetch(offset: 65536, length: 65536).done,
          throwsStateError,
        );
        expect((await otherScope.stats()).cachedBytes, 0);
        for (var attempt = 0; attempt < 2; attempt++) {
          await expectLater(
            corrupt.prefetch(length: 65536).done,
            throwsStateError,
          );
          expect((await corrupt.stats()).cachedBytes, 0);
        }
        report['gatewayMime'] = {
          'unverifiedRejected': true,
          'crossScopeRejected': true,
          'corruptPrefixRejectedWithoutCache': true,
          'accepted': accepted.toJson(),
        };
        save();
      } finally {
        await unverified.release();
        await trusted.release();
        await otherScope.release();
        await corrupt.release();
      }
    },
  );

  testWidgets(
    'prefetch is consumed across renewed URLs without another origin request',
    (tester) async {
      final results = <Map<String, Object?>>[];
      for (var index = 0; index < samples.length; index++) {
        final sample = samples[index];
        final group = 'warm$index';
        final warm = await register(sample, descriptor(sample, group));
        try {
          expect((await warm.stats()).cachedBytes, 0);
          for (
            var start = 0;
            start < sample.contentLength!;
            start += 256 * 1024
          ) {
            await warm
                .prefetch(
                  offset: start,
                  length: min(256 * 1024, sample.contentLength! - start),
                )
                .done;
          }
          final before = await warm.stats();
          expect(before.cachedBytes, sample.contentLength);
          expect(before.prefetchUpstreamBytes, sample.contentLength);
          final requestCount = await requests(sample, group);
          expect(requestCount, greaterThan(0));
          // A released prefetch lease is replaced by a new authorized lease with
          // a different signed URL. That URL is already expired: cache hits are
          // legal, while a missed range would be rejected before opening HTTP.
          await warm.release();
          final active = await register(
            sample,
            descriptor(sample, group, expiredUrl: true),
          );
          try {
            final checks = await playback(tester, active);
            final after = await active.stats();
            expect(after.playbackCachedBytes, greaterThan(0));
            expect(after.playbackUpstreamBytes, 0);
            final afterRequests = await requests(sample, group);
            expect(afterRequests, requestCount);
            results.add({
              'sampleIndex': index,
              'prefetch': before.toJson(),
              'playback': after.toJson(),
              'originRequestsAfterPrefetch': requestCount,
              'originRequestsAfterPlayback': afterRequests,
              ...checks,
            });
          } finally {
            await active.release();
          }
        } finally {
          await warm.release();
        }
      }
      report['prewarmAndRenewedUrl'] = results;
      save();
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  testWidgets(
    'cancel and release one lease preserve another lease and its cache',
    (tester) async {
      final sample = samples.first;
      final media = descriptor(sample, 'cancel', mode: 'slow');
      final first = await register(sample, media);
      final sibling = await register(sample, media);
      try {
        final cancelled = first.prefetch(length: 65536);
        final rejected = expectLater(cancelled.done, throwsStateError);
        final retained = sibling.prefetch(length: 65536);
        final watch = Stopwatch()..start();
        while ((await first.stats()).prefetchUpstreamBytes == 0 &&
            watch.elapsed < const Duration(seconds: 5)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect((await first.stats()).prefetchUpstreamBytes, greaterThan(0));
        await cancelled.cancel();
        await first.release();
        await rejected;
        await retained.done;
        expect(
          (await sibling.stats()).cachedBytes,
          greaterThanOrEqualTo(65536),
        );
        final mediaRequests = await requests(sample, 'cancel');
        expect(mediaRequests, 1);
        report['cancelIsolation'] = {
          'originMediaRequests': mediaRequests,
          'cancelledTaskRejected': true,
          'siblingCompleted': true,
          'siblingStats': (await sibling.stats()).toJson(),
        };
        save();
      } finally {
        await first.release();
        await sibling.release();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  testWidgets(
    'invalid response identity and offsets are never published as cache hits',
    (tester) async {
      final rows = <Map<String, Object?>>[];
      for (final mode in ['wrong_etag', 'wrong_range']) {
        final sample = samples.first;
        final lease = await register(
          sample,
          descriptor(sample, mode, mode: mode),
        );
        try {
          await expectLater(
            lease.prefetch(length: 65536).done,
            throwsStateError,
          );
          final stats = await lease.stats();
          expect(stats.cachedBytes, 0);
          expect(stats.prefetchUpstreamBytes, 0);
          rows.add({'fault': mode, 'stats': stats.toJson(), 'rejected': true});
        } finally {
          await lease.release();
        }
      }
      report['invalidResponses'] = rows;
      save();
    },
  );

  testWidgets(
    'permissions versions and native access expiry isolate cached data',
    (tester) async {
      final sample = samples.first;
      final group = 'warm0';
      final otherScope = await register(
        sample,
        descriptor(sample, group, scope: 'other-user'),
      );
      final otherVersion = await register(
        sample,
        descriptor(sample, group, etag: '"different-version"'),
      );
      final expiring = await register(
        sample,
        descriptor(
          sample,
          group,
          access: DateTime.now().add(const Duration(seconds: 2)),
        ),
      );
      try {
        expect((await otherScope.stats()).cachedBytes, 0);
        expect((await otherVersion.stats()).cachedBytes, 0);
        await expectLater(
          otherVersion.prefetch(length: 65536).done,
          throwsStateError,
        );
        expect((await otherVersion.stats()).cachedBytes, 0);
        await Future<void>.delayed(const Duration(milliseconds: 2200));
        // Bypass the Dart cache wrapper to exercise native expiry on player creation.
        final native = VideoPlayerController.networkUrl(expiring.playbackUri);
        try {
          await expectLater(native.initialize(), throwsA(anything));
        } finally {
          await native.dispose();
        }
        report['scopeVersionAndExpiry'] = {
          'otherScopeStats': (await otherScope.stats()).toJson(),
          'otherVersionStats': (await otherVersion.stats()).toJson(),
          'otherScopeCold': true,
          'otherVersionCold': true,
          'wrongVersionRejected': true,
          'nativeExpiredLeaseRejected': true,
        };
        save();
      } finally {
        await otherScope.release();
        await otherVersion.release();
        await expiring.release();
      }
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );
  testWidgets('seek cancel play and disposal invalidate preparation receipts', (
    tester,
  ) async {
    final sample = samples.first;
    final lease = await register(
      sample,
      descriptor(sample, 'warm0', expiredUrl: true),
    );
    final controller = player(lease);
    final api = BrightonIOSPreroll();
    try {
      await mount(tester, controller);
      await controller.pause();
      await controller.seekTo(const Duration(seconds: 2));
      await waitFor(
        tester,
        () => controller.lastOutputFrame?.target == const Duration(seconds: 2),
      );
      final old = api.prepare(
        controller.videoPlayerControllerOrNull!,
        lease: lease,
        target: const Duration(seconds: 2),
      );
      await controller.seekTo(const Duration(seconds: 6));
      final oldResult = await old.done;
      await waitFor(
        tester,
        () => controller.lastOutputFrame?.target == const Duration(seconds: 6),
      );
      expect(
        await api.current(controller.videoPlayerControllerOrNull!),
        isNull,
      );
      final current = api.prepare(
        controller.videoPlayerControllerOrNull!,
        lease: lease,
        target: const Duration(seconds: 6),
      );
      final receipt = await current.done;
      expect(receipt['outcome'], 'ready');
      await old.cancel();
      expect(
        (await api.current(controller.videoPlayerControllerOrNull!))?['ticket'],
        current.ticket,
      );
      await current.cancel();
      expect(
        await api.current(controller.videoPlayerControllerOrNull!),
        isNull,
      );
      final next = await api
          .prepare(
            controller.videoPlayerControllerOrNull!,
            lease: lease,
            target: const Duration(seconds: 6),
          )
          .done;
      expect(next['outcome'], 'ready');
      await controller.play();
      expect(
        await api.current(controller.videoPlayerControllerOrNull!),
        isNull,
      );
      final nativePlayer = controller.videoPlayerControllerOrNull!;
      await tester.pumpWidget(const SizedBox());
      await controller.close();
      expect(await api.current(nativePlayer), isNull);
      report['prerollInvalidation'] = {
        'oldOutcome': oldResult['outcome'],
        'seekInvalidated': true,
        'oldCancelPreservedNew': true,
        'cancelInvalidated': true,
        'playInvalidated': true,
        'disposeInvalidated': true,
      };
    } finally {
      await controller.close();
      await lease.release();
    }
    save();
  });
  testWidgets(
    'cold rapid seeks cancel old loading requests and keep the final target',
    (tester) async {
      final sample = samples.first;
      final lease = await register(
        sample,
        descriptor(sample, 'coldseek', mode: 'slow'),
      );
      final controller = player(lease);
      try {
        await mount(tester, controller);
        await waitFor(
          tester,
          () => controller.lastOutputFrame != null,
          seconds: 20,
        );
        await controller.pause();
        final first = controller.seekTo(const Duration(seconds: 6));
        await Future<void>.delayed(const Duration(milliseconds: 200));
        final last = controller.seekTo(const Duration(seconds: 2));
        await Future.wait([first, last]);
        await waitFor(
          tester,
          () =>
              controller.lastOutputFrame?.target == const Duration(seconds: 2),
          seconds: 20,
        );
        final position =
            (await controller.videoPlayerControllerOrNull!.position)!;
        expect(position.inMilliseconds, closeTo(2000, 200));
        expect(controller.hasError, isFalse);
        final targetFrame = controller.lastOutputFrame!.toJson();
        await tester.pumpWidget(const SizedBox());
        await controller.close();
        final stats = await lease.stats();
        expect(
          stats.rangeRecords.any((r) => (r['startOffset'] as int) > 0),
          isTrue,
        );
        report['coldRapidSeek'] = {
          'positionMs': position.inMilliseconds,
          'targetFrame': targetFrame,
          'stats': stats.toJson(),
          'finalTargetOnly': true,
        };
        save();
      } finally {
        await controller.close();
        await lease.release();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
  testWidgets('portrait demo warms plays seeks and releases before returning', (
    tester,
  ) async {
    await app.main();
    await tester.pump();
    final open = find.widgetWithText(FilledButton, 'iOS 区间与准备');
    await tester.ensureVisible(open);
    await tester.tap(open);
    await waitFor(
      tester,
      () => find.byType(IOSRangeDemoPage).evaluate().isNotEmpty,
    );
    final play = find.widgetWithText(FilledButton, '播放');
    await tester.tap(find.widgetWithText(FilledButton, '预取 256 KiB'));
    await waitFor(
      tester,
      () => tester.widget<FilledButton>(play).onPressed != null,
    );
    await tester.tap(find.widgetWithText(FilledButton, '准备 25%'));
    await waitFor(
      tester,
      () => tester.widget<FilledButton>(play).onPressed != null,
    );
    expect(find.textContaining('本次准备结果：ready'), findsOneWidget);
    await tester.tap(find.widgetWithText(OutlinedButton, '取消准备'));
    await waitFor(
      tester,
      () => find.textContaining('本次准备结果：cancelled').evaluate().isNotEmpty,
    );
    await tester.tap(play);
    await waitFor(
      tester,
      () => find.byType(BrightonVideoPlayer).evaluate().isNotEmpty,
    );
    await waitFor(
      tester,
      () => tester.widget<FilledButton>(play).onPressed != null,
    );
    await tester.tap(find.widgetWithText(OutlinedButton, '暂停'));
    await waitFor(
      tester,
      () => tester.widget<FilledButton>(play).onPressed != null,
    );
    await tester.tap(find.widgetWithText(OutlinedButton, '跳到 75%'));
    await waitFor(
      tester,
      () => tester.widget<FilledButton>(play).onPressed != null,
    );
    final playerWidget = tester.widget<BrightonVideoPlayer>(
      find.byType(BrightonVideoPlayer),
    );
    final position =
        (await playerWidget.controller.videoPlayerControllerOrNull!.position)!;
    expect(position.inMilliseconds, closeTo(6000, 200));
    final size = MediaQuery.sizeOf(
      tester.element(find.byType(IOSRangeDemoPage)),
    );
    expect(size.height, greaterThan(size.width));
    await tester.pageBack();
    await tester.pageBack();
    await waitFor(
      tester,
      () => find.byType(IOSRangeDemoPage).evaluate().isEmpty,
    );
    expect(find.byType(app.DemoPage), findsOneWidget);
    report['portraitDemo'] = {
      'nativeSeekPositionMs': position.inMilliseconds,
      'portrait': true,
      'releaseBeforeReturn': true,
      'doubleBackHandled': true,
    };
    save();
    await tester.pumpWidget(const SizedBox());
    await Future<void>.delayed(const Duration(milliseconds: 300));
  }, timeout: const Timeout(Duration(minutes: 1)));
}
