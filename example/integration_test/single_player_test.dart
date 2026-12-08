import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:brighton_native_android/brighton_native_android.dart'
    as android_native;
import 'package:brighton_native_android/frame_source.dart';
import 'package:brighton_native_android/shared_cache.dart';
import 'package:brighton_native_avfoundation/brighton_native_avfoundation.dart'
    as ios_native;
import 'package:brighton_native_avfoundation/frame_source.dart';
import 'package:brighton_native_avfoundation/range_cache.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_android/video_player_android.dart'
    as android_official;
// Pinned transitive official backend, explicitly selected for the direct path.
// ignore: depend_on_referenced_packages
import 'package:video_player_avfoundation/video_player_avfoundation.dart'
    as ios_official;

/// Single controller and single public view. No Feed/session/pager is created.
class _ObservedPlayer extends VideoPlayerController {
  _ObservedPlayer(
    super.url,
    Map<String, String> headers,
    VideoViewType type,
    this.record,
  ) : super.networkUrl(httpHeaders: headers, viewType: type);
  final void Function(String, Duration?) record;
  @override
  Future<void> play() {
    record('play', null);
    return super.play();
  }

  @override
  Future<void> pause() {
    record('pause', null);
    return super.pause();
  }

  @override
  Future<void> seekTo(Duration position) {
    record('seek', position);
    return super.seekTo(position);
  }
}

class _Single {
  _Single(
    this.t,
    this.sample,
    this.route,
    this.row, {
    this.platformView = false,
    this.useDefaultView = false,
  });
  final WidgetTester t;
  final VideoSample sample;
  final String route;
  final Map<String, Object?> row;
  final bool platformView;
  final bool useDefaultView;
  bool get native => route == 'native_cache';
  late BrightonVideoController controller;
  BrightonIOSRangeLease? iosLease;
  BrightonNativeCacheLease? androidLease;
  final created = <VideoPlayerController>[];
  final events = <Map<String, Object?>>[];
  final frames = <Map<String, Object?>>[];
  final commands = <Map<String, Object?>>[];
  StreamSubscription<BrightonPlaybackEvent>? eventSub;
  StreamSubscription<BrightonOutputFrame>? frameSub;
  Future<void>? initialization;
  final watch = Stopwatch();
  final captureId = DateTime.now().microsecondsSinceEpoch;
  var imageSequence = 0;
  VideoPlayerController get player => controller.videoPlayerControllerOrNull!;
  bool _hasController = false;

  Future<void> tick([int ms = 30]) async {
    await t.pump();
    await Future<void>.delayed(Duration(milliseconds: ms));
  }

  Future<void> wait(int ms) async {
    final w = Stopwatch()..start();
    while (w.elapsedMilliseconds < ms) {
      await tick();
    }
  }

  Future<void> until(bool Function() ready, {int ms = 20000}) async {
    final w = Stopwatch()..start();
    while (!ready() && w.elapsedMilliseconds < ms) {
      await tick();
    }
    expect(
      ready(),
      true,
      reason:
          'Single player wait: ${row['phase']} (${w.elapsedMilliseconds}ms)',
    );
  }

  Future<T> drive<T>(Future<T> work, {int ms = 20000}) async {
    var done = false;
    final handled = work.whenComplete(() => done = true);
    handled.ignore();
    await until(() => done, ms: ms);
    return handled;
  }

  Future<Map<String, Object?>?> stats() async {
    if (iosLease != null) return (await iosLease!.stats()).toJson();
    if (androidLease != null) return (await androidLease!.stats()).toJson();
    return null;
  }

  int id(VideoPlayerController v) {
    // Diagnostic identifier only; no controller private state is altered.
    // ignore: invalid_use_of_visible_for_testing_member
    return v.playerId;
  }

  /// Direct native per-player Pigeon query; bypasses disposed Dart maps.
  /// getPosition returns a standard integer (no custom Pigeon model types).
  Future<bool> nativePositionAvailable(int playerId) async {
    final package = Platform.isIOS
        ? (native
              ? 'brighton_native_avfoundation'
              : 'video_player_avfoundation')
        : (native ? 'brighton_native_android' : 'video_player_android');
    final method = Platform.isIOS ? 'getPosition' : 'getCurrentPosition';
    final reply = await BasicMessageChannel<Object?>(
      'dev.flutter.pigeon.$package.VideoPlayerInstanceApi.$method.$playerId',
      const StandardMessageCodec(),
    ).send(null).timeout(const Duration(seconds: 2));
    return reply is List && reply.length == 1 && reply.first is num;
  }

  Future<void> create() async {
    if (Platform.isIOS) {
      if (native) {
        ios_native.AVFoundationVideoPlayer.registerWith();
      } else {
        ios_official.AVFoundationVideoPlayer.registerWith();
      }
    } else {
      if (native) {
        android_native.AndroidVideoPlayer.registerWith();
      } else {
        android_official.AndroidVideoPlayer.registerWith();
      }
    }
    final registration = Stopwatch()..start();
    VideoCacheAdapter? adapter;
    var uri = sample.url;
    if (native) {
      if (Platform.isIOS) {
        iosLease = await BrightonIOSRangeCache().register(
          sample.toDemoSource(),
          contentLength: sample.contentLength!,
        );
        uri = iosLease!.playbackUri.toString();
        adapter = BrightonIOSVideoCacheAdapter(iosLease!);
      } else {
        androidLease = await BrightonAndroidSharedCache().register(
          sample.toDemoSource(),
          contentLength: sample.contentLength!,
        );
        uri = androidLease!.playbackUri.toString();
        adapter = BrightonNativeVideoCacheAdapter(androidLease!);
      }
    }
    row['registrationMs'] = registration.elapsedMilliseconds;
    row['cachedBefore'] = await stats();
    controller = BrightonVideoController(
      sourceUrl: uri,
      autoPlay: true,
      loop: false,
      playbackStrategy: BrightonPlaybackStrategy.directOnly,
      enableBackgroundCaching: false,
      cacheAdapter: adapter,
      viewType: platformView
          ? VideoViewType.platformView
          : useDefaultView
          ? null
          : VideoViewType.textureView,
      frameBinding: native
          ? BrightonFrameBinding(
              source: Platform.isIOS
                  ? BrightonAVFrameSource(
                      observationWindow: const Duration(seconds: 20),
                    )
                  : BrightonAndroidFrameSource(
                      observationWindow: const Duration(seconds: 20),
                    ),
              resourceDigest: sample.toDemoSource().key.digest,
            )
          : null,
      playerFactory: (uri, headers, type) {
        row['selectedViewType'] = type.name;
        final v = _ObservedPlayer(uri, headers, type, (command, target) {
          if (commands.length < 128) {
            commands.add({
              'command': command,
              'elapsedMs': watch.elapsedMilliseconds,
              if (target != null) 'targetMs': target.inMilliseconds,
            });
          }
        });
        created.add(v);
        return v;
      },
    );
    _hasController = true;
    eventSub = controller.events.listen((e) {
      if (e.type == BrightonPlaybackEventType.playbackProgressObserved) {
        row['playbackProgressObservedMs'] = watch.elapsedMilliseconds;
      }
      if (events.length < 96) {
        events.add({
          'type': e.type.name,
          'elapsedMs': e.elapsed.inMilliseconds,
          'generation': e.generation,
          'route': e.route?.name,
          'operationId': e.operationId,
          'positionMs': e.position?.inMilliseconds,
        });
      }
    });
    frameSub = controller.outputFrames.listen((f) {
      if (frames.length < 64) frames.add(f.toJson());
    });
    row['events'] = events;
    row['frames'] = frames;
    row['commands'] = commands;
    row['viewType'] = platformView ? 'explicit_platform_view' : 'texture_view';
    row['viewSelection'] = useDefaultView ? 'controller_default' : 'explicit';
    row['frameObservationWindowMs'] = native ? 20000 : 0;
  }

  Future<void> start() async {
    await create();
    watch.start();
    initialization = controller.initialize().then((_) {
      row['initializeCompletedMs'] = watch.elapsedMilliseconds;
    });
    initialization!.ignore();
    await t.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          appBar: AppBar(title: Text(sample.title)),
          body: Center(
            child: SizedBox(
              width: 320,
              height: 560,
              child: BrightonVideoPlayer(
                controller: controller,
                autoRotate: false,
                fullscreenOrientations: const [DeviceOrientation.portraitUp],
                restoreOrientations: const [DeviceOrientation.portraitUp],
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.byType(PageView), findsNothing);
  }

  Future<void> ready() async {
    await drive(initialization!);
    row['initializeReturnedObservedMs'] = watch.elapsedMilliseconds;
    debugPrintSynchronously(
      'BRIGHTON_SINGLE_PHASE=${jsonEncode({'route': route, 'source': row['sourceIndex'], 'phase': 'initialized', 'elapsedMs': watch.elapsedMilliseconds, 'hasError': controller.hasError})}',
    );
    expect(controller.hasError, false, reason: controller.errorType.name);
    expect(controller.isInitialized, true);
    await until(() => find.byType(VideoPlayer).evaluate().length == 1);
    await t.pump();
    expect(await nativePositionAvailable(id(player)), true);
    row['nativePositionPositiveControl'] = true;
    if (!platformView) {
      row['startupObservationBudgetMs'] = 30000;
      row['firstRaster'] = await picture(
        'first',
        save: true,
        budgetMs: 30000 - watch.elapsedMilliseconds,
      );
      row['firstNonBlackVideoLayerObservedMs'] = watch.elapsedMilliseconds;
    }
  }

  Future<Map<String, Object?>> picture(
    String phase, {
    bool save = false,
    int budgetMs = 6000,
  }) async {
    final end = Stopwatch()..start();
    while (true) {
      await tick();
      final finder = find
          .ancestor(
            of: find.byType(VideoPlayer),
            matching: find.byType(RepaintBoundary),
          )
          .first;
      final boundary = t.renderObject<RenderRepaintBoundary>(finder);
      if (boundary.debugNeedsPaint) {
        expect(end.elapsedMilliseconds, lessThan(budgetMs));
        continue;
      }
      final image = await boundary.toImage(pixelRatio: .25);
      try {
        final data = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!.buffer.asUint8List();
        var bright = 0, hash = 2166136261;
        for (var i = 0; i < data.length; i += 4) {
          if (data[i] + data[i + 1] + data[i + 2] > 90) bright++;
          hash = ((hash ^ data[i]) * 16777619) & 0xffffffff;
          hash = ((hash ^ data[i + 1]) * 16777619) & 0xffffffff;
          hash = ((hash ^ data[i + 2]) * 16777619) & 0xffffffff;
        }
        final fraction = bright / (data.length / 4);
        if (fraction > .05) {
          final result = <String, Object?>{
            'phase': phase,
            'hash': hash.toRadixString(16),
            'brightFraction': fraction,
            'positionMs': (await player.position)!.inMilliseconds,
          };
          if (save) {
            final path =
                '${Directory.systemTemp.path}/single48-${sample.id}-$captureId-${++imageSequence}.png';
            final png = (await image.toByteData(
              format: ui.ImageByteFormat.png,
            ))!;
            await File(path).writeAsBytes(png.buffer.asUint8List());
            result['imagePath'] = path;
          }
          return result;
        }
        expect(
          end.elapsedMilliseconds,
          lessThan(budgetMs),
          reason: 'Video-only raster remains black',
        );
      } finally {
        image.dispose();
      }
    }
  }

  Future<void> progress([int ms = 500]) async {
    final origin = (await player.position)!;
    final w = Stopwatch()..start();
    var p = origin;
    while ((p - origin).inMilliseconds < ms &&
        !controller.hasError &&
        w.elapsedMilliseconds < 15000) {
      await tick(80);
      p = (await player.position)!;
    }
    expect(controller.hasError, false, reason: controller.errorType.name);
    if ((p - origin).inMilliseconds < ms) {
      row['progressFailure'] = {
        'requiredAdvanceMs': ms,
        'observedAdvanceMs': (p - origin).inMilliseconds,
        'waitMs': w.elapsedMilliseconds,
        'positionMs': p.inMilliseconds,
        'playing': controller.isPlaying,
        'buffering': controller.isBuffering,
        'completed': controller.isCompleted,
        'durationMs': controller.duration.inMilliseconds,
        'buffered': [
          for (final r in controller.buffered)
            {'startMs': r.start.inMilliseconds, 'endMs': r.end.inMilliseconds},
        ],
        'cache': await stats(),
      };
    }
    expect((p - origin).inMilliseconds, greaterThanOrEqualTo(ms));
  }

  Future<void> seek(double fraction) async {
    final timing = Stopwatch()..start();
    final target = Duration(
      microseconds: (controller.duration.inMicroseconds * fraction).round(),
    );
    await drive(controller.seekTo(target));
    final commandReturned = timing.elapsedMilliseconds;
    await until(
      () => ((controller.position - target).inMilliseconds).abs() <= 200,
    );
    expect(
      ((await player.position)! - target).inMilliseconds.abs(),
      lessThanOrEqualTo(200),
    );
    if (native) {
      await until(
        () => controller.lastOutputFrame?.target == target,
        ms: 20000,
      );
      expect(
        (controller.lastOutputFrame!.pts! - target).inMilliseconds.abs(),
        lessThanOrEqualTo(200),
      );
    }
    (row.putIfAbsent('seekObservations', () => <Map<String, Object?>>[])
            as List)
        .add({
          'targetMs': target.inMilliseconds,
          'commandReturnedMs': commandReturned,
          'targetFrameObservedMs': native ? timing.elapsedMilliseconds : null,
          'positionQueriedMs': (await player.position)!.inMilliseconds,
        });
  }

  Future<void> controls() async {
    debugPrintSynchronously('BRIGHTON_SINGLE_PHASE=$route controls');
    row['phase'] = 'controls';
    await progress();
    await drive(controller.pause());
    final paused = (await player.position)!;
    await wait(500);
    expect(
      ((await player.position)! - paused).inMilliseconds.abs(),
      lessThan(150),
    );
    final observations = <Map<String, Object?>>[];
    row['controlRasters'] = observations;
    for (final fraction in [.25, .75]) {
      await seek(fraction);
      expect(controller.isPlaying, false);
      await wait(150);
      if (!platformView) {
        observations.add(await picture('seek$fraction', save: true));
      }
    }
    final operations = [
      for (final f in [.1, .7, .2, .9, .4])
        controller.seekTo(
          Duration(
            microseconds: (controller.duration.inMicroseconds * f).round(),
          ),
        ),
    ];
    await drive(Future.wait(operations));
    final finalTarget = controller.duration * .4;
    expect(
      ((await player.position)! - finalTarget).inMilliseconds.abs(),
      lessThanOrEqualTo(200),
    );
    expect(controller.isPlaying, false);
    await drive(
      Future.wait([
        controller.play(),
        controller.pause(),
        controller.play(),
        controller.pause(),
      ]),
    );
    expect(controller.isPlaying, false);
    await drive(controller.play());
    await progress();
    row['pausedSeekAndLatestIntentPassed'] = true;
    final beforeFullscreen = id(player);
    controller.enterFullscreen();
    await wait(450);
    expect(controller.isFullscreen, true);
    expect(id(player), beforeFullscreen);
    await progress(250);
    if (!platformView) {
      row['fullscreenRaster'] = await picture('portrait_fullscreen');
    }
    controller.exitFullscreen();
    await wait(450);
    expect(controller.isFullscreen, false);
    expect(find.byType(VideoPlayer), findsOneWidget);
    expect(id(player), beforeFullscreen);
    expect(t.view.physicalSize.height, greaterThan(t.view.physicalSize.width));
    row['portraitFullscreenRoundTripPassed'] = true;
  }

  Future<void> fullPlayback() async {
    debugPrintSynchronously('BRIGHTON_SINGLE_PHASE=$route full_playback');
    row['phase'] = 'full_playback';
    await drive(controller.pause());
    await seek(0);
    await drive(controller.play());
    final w = Stopwatch()..start(), timeline = <Map<String, Object?>>[];
    row['timeline'] = timeline;
    var last = (await player.position)!.inMilliseconds,
        lastMoved = 0,
        maxGap = 0,
        lastImage = -2000;
    final hashes = <Object?>{};
    while (!controller.isCompleted &&
        !controller.hasError &&
        w.elapsedMilliseconds < 90000) {
      await tick(100);
      final p = (await player.position)!.inMilliseconds;
      if (p > last + 20) {
        maxGap = mathMax(maxGap, w.elapsedMilliseconds - lastMoved);
        lastMoved = w.elapsedMilliseconds;
      }
      last = p;
      if (w.elapsedMilliseconds - lastImage >= 2000) {
        final raster = platformView
            ? <String, Object?>{}
            : await picture('full');
        if (raster['hash'] != null) hashes.add(raster['hash']);
        timeline.add({
          'ms': w.elapsedMilliseconds,
          'positionMs': p,
          'buffering': controller.isBuffering,
          ...raster,
        });
        lastImage = w.elapsedMilliseconds;
      }
    }
    row['fullPlaybackElapsedMs'] = w.elapsedMilliseconds;
    row['maxClockNonAdvanceObservedMs'] = maxGap;
    row['uniquePlaybackRasters'] = hashes.length;
    expect(controller.hasError, false, reason: controller.errorType.name);
    expect(controller.isCompleted, true);
    expect(
      (await player.position)!.inMilliseconds,
      greaterThanOrEqualTo(controller.duration.inMilliseconds - 250),
    );
    if (!platformView) expect(hashes.length, greaterThanOrEqualTo(3));
    await drive(controller.play());
    await progress();
    expect((await player.position)!.inMilliseconds, lessThan(3000));
    row['EOFReplayPassed'] = true;
  }

  Future<Map<String, Object?>> close() async {
    if (!_hasController) return {};
    final ids = <int>{
      for (final p in created)
        if (id(p) >= 0) id(p),
    };
    final positives = <int>[];
    for (final i in ids) {
      if (await nativePositionAvailable(i)) positives.add(i);
    }
    final w = Stopwatch()..start();
    await t.pumpWidget(const SizedBox());
    await drive(controller.close());
    final releaseMs = w.elapsedMilliseconds;
    final cache = await stats();
    await iosLease?.release();
    await androidLease?.release();
    iosLease = null;
    androidLease = null;
    for (final i in ids) {
      expect(
        await nativePositionAvailable(i),
        false,
        reason: 'Native player $i still queryable',
      );
    }
    await eventSub?.cancel();
    await frameSub?.cancel();
    _hasController = false;
    return {
      'closeObservedMs': releaseMs,
      'knownNativeIds': ids.toList(),
      'nativePositiveControlIds': positives,
      'oldNativeIdsRejected': ids.length,
      'cacheAtClose': cache,
      'rssBytes': ProcessInfo.currentRss,
    };
  }
}

int mathMax(int a, int b) => a > b ? a : b;

class _Fault {
  final client = HttpClient();
  Future<Map<String, dynamic>> get(
    String group,
    String path, [
    String? mode,
  ]) async {
    final uri = Uri.parse(
      '${const String.fromEnvironment('FAULT_BASE')}/$path',
    ).replace(queryParameters: {'group': group, 'mode': ?mode});
    final r = await (await client.getUrl(uri)).close();
    expect(r.statusCode, 200);
    return jsonDecode(await utf8.decoder.bind(r).join())
        as Map<String, dynamic>;
  }

  Future<void> control(String group, String mode) async {
    await get(group, '_control', mode);
  }

  Future<Map<String, dynamic>> until(
    _Single h,
    String group,
    bool Function(Map) done,
  ) async {
    var s = await get(group, '_stats');
    final w = Stopwatch()..start();
    while (!done(s) && w.elapsedMilliseconds < 6000) {
      await h.wait(100);
      s = await get(group, '_stats');
    }
    expect(done(s), true, reason: 'Fault not exercised / not drained');
    return s;
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const suite = String.fromEnvironment('SINGLE_SUITE', defaultValue: 'all');
  const selectedRoute = String.fromEnvironment(
    'SINGLE_ROUTE',
    defaultValue: 'both',
  );
  const limit = int.fromEnvironment('SINGLE_LIMIT', defaultValue: 5);
  const full = bool.fromEnvironment('SINGLE_FULL_PLAY', defaultValue: true);
  const defaultView = bool.fromEnvironment('SINGLE_DEFAULT_VIEW');
  final routes = [
    if (selectedRoute == 'both' || selectedRoute == 'official')
      'official_direct',
    if (selectedRoute == 'both' || selectedRoute == 'native') 'native_cache',
  ];
  const local = bool.fromEnvironment('SINGLE_LOCAL');
  final originals = decodeVideoSamples(
    local
        ? const String.fromEnvironment('FAULT_SAMPLES')
        : const String.fromEnvironment('VIDEO_SAMPLES'),
  );
  var seq = 0;
  final run = DateTime.now().microsecondsSinceEpoch;
  VideoSample identity(VideoSample s) => VideoSample(
    id: 's48-$run-${++seq}',
    title: s.title,
    url: s.url,
    etag: s.etag,
    contentLength: s.contentLength,
  );
  Map<String, Object?> report(String route, String scenario) => {
    'platform': Platform.operatingSystem,
    'route': route,
    'scenario': scenario,
    'passed': false,
    'singlePlayerOnly': true,
    'feedSessionCreated': false,
    'physicalDeviceAcceptance': false,
    'visibleFrameEvidence': 'video_only_flutter_raster_not_physical_display',
    'CDNColdControlled': false,
    'OSMediaCacheControlled': false,
    'mediaSource': scenario != 'public' && scenario != 'explicit_platform_view'
        ? 'original_byte_loopback'
        : local
        ? 'original_byte_loopback'
        : 'public_CDN',
  };
  if (suite == 'all' || suite == 'public') {
    for (final route in routes) {
      for (var i = 0; i < originals.length && i < limit; i++) {
        final index = i;
        testWidgets('single $route public sample ${index + 1}', (t) async {
          await SystemChrome.setPreferredOrientations([
            DeviceOrientation.portraitUp,
          ]);
          final row = report(route, 'public')..['sourceIndex'] = index + 1;
          final h = _Single(
            t,
            identity(originals[index]),
            route,
            row,
            useDefaultView: defaultView,
          );
          try {
            row['phase'] = 'cold_start';
            await h.start();
            await h.ready();
            await h.controls();
            if (full) await h.fullPlayback();
            row['close'] = await h.close();
            final warm = <String, Object?>{};
            final reopened = _Single(
              t,
              h.sample,
              route,
              warm,
              useDefaultView: defaultView,
            );
            row['reopen'] = warm;
            try {
              await reopened.start();
              await reopened.ready();
              await reopened.progress();
              warm['close'] = await reopened.close();
            } finally {
              await reopened.close();
            }
            expect(
              t.view.physicalSize.height,
              greaterThan(t.view.physicalSize.width),
            );
            row['passed'] = true;
          } catch (e) {
            row['failureType'] = e.runtimeType.toString();
            if (h._hasController) {
              row['errorType'] = h.controller.errorType.name;
            }
            rethrow;
          } finally {
            row['finalClose'] = await h.close();
            debugPrintSynchronously(
              'BRIGHTON_SINGLE_RESULT=${jsonEncode(row)}',
            );
          }
        }, timeout: const Timeout(Duration(minutes: 3)));
      }
    }
  }
  if (suite == 'all' || suite == 'faults' || suite == 'intent') {
    for (final route in routes) {
      for (final kind in [
        if (suite == 'intent') ...[
          'body_pause_ready',
          'body_pause_gesture',
        ] else ...[
          'headers',
          'body_recover',
          'body_pause',
          'timeout_retry',
          'close_initializing',
        ],
      ]) {
        testWidgets('single $route controlled $kind', (t) async {
          await SystemChrome.setPreferredOrientations([
            DeviceOrientation.portraitUp,
          ]);
          final f = _Fault(), group = 'single48-$run-${++seq}';
          final s = decodeVideoSamples(
            const String.fromEnvironment('FAULT_SAMPLES'),
          ).first;
          final sample = identity(
            VideoSample(
              id: s.id,
              title: s.title,
              url: Uri.parse(
                s.url,
              ).replace(queryParameters: {'group': group}).toString(),
              etag: s.etag,
              contentLength: s.contentLength,
            ),
          );
          final row = report(route, kind)..['fixtureGroup'] = group;
          final h = _Single(t, sample, route, row);
          try {
            row['phase'] = kind;
            if (!kind.startsWith('body')) await f.control(group, 'headers');
            await h.start();
            if (kind == 'headers') {
              row['blocked'] = await f.until(
                h,
                group,
                (s) => (s['heldHeaders'] as int) > 0,
              );
              await h.wait(2000);
              await f.control(group, 'good');
              await h.ready();
              await h.progress();
            } else if (kind == 'timeout_retry') {
              await f.until(h, group, (s) => (s['heldHeaders'] as int) > 0);
              final w = Stopwatch()..start();
              await h.until(() => h.controller.hasError, ms: 20000);
              row['errorObservedMs'] = w.elapsedMilliseconds;
              row['expectedErrorType'] = h.controller.errorType.name;
              await t.pump();
              expect(find.text('点击重试'), findsOneWidget);
              await f.control(group, 'good');
              await t.tap(find.text('点击重试'));
              await h.until(
                () => h.controller.isInitialized && !h.controller.hasError,
              );
              await h.progress();
              row['retryRaster'] = await h.picture('retry', save: true);
            } else if (kind == 'close_initializing') {
              row['blocked'] = await f.until(
                h,
                group,
                (s) => (s['heldHeaders'] as int) > 0,
              );
              row['close'] = await h.close();
              await f.control(group, 'good');
              await h.drive(h.initialization!, ms: 16000);
              expect(h.controller.isDisposed, true);
              expect(find.byType(VideoPlayer), findsNothing);
            } else {
              await h.ready();
              await h.progress();
              await f.control(group, 'body');
              row['blocked'] = await f.until(
                h,
                group,
                (s) => (s['heldBody'] as int) > 0,
              );
              final observations = <Map<String, Object?>>[];
              row['blockedObservations'] = observations;
              final w = Stopwatch()..start();
              var last = (await h.player.position)!,
                  stable = 0,
                  lastImage = -1000;
              while (stable < 900 &&
                  !h.controller.hasError &&
                  w.elapsedMilliseconds < 16000) {
                await h.wait(150);
                if (h.controller.hasError) break;
                final p = (await h.player.position)!;
                stable = (p - last).inMilliseconds.abs() < 60
                    ? stable + 150
                    : 0;
                last = p;
                if (w.elapsedMilliseconds - lastImage > 1000) {
                  observations.add({
                    'ms': w.elapsedMilliseconds,
                    'positionMs': p.inMilliseconds,
                    'buffering': h.controller.isBuffering,
                    ...await h.picture('blocked'),
                  });
                  lastImage = w.elapsedMilliseconds;
                }
              }
              row['clockStableMs'] = stable;
              row['errorDuringBodyHold'] = h.controller.hasError;
              expect(stable >= 900 || h.controller.hasError, true);
              if (!h.controller.hasError) {
                expect(
                  last,
                  lessThan(h.controller.duration - const Duration(seconds: 1)),
                  reason: 'Media completion cannot count as network starvation',
                );
              }
              if (kind == 'body_pause_ready' || kind == 'body_pause_gesture') {
                await h.until(
                  () =>
                      h.controller.isBuffering &&
                      (Platform.isIOS || !h.controller.isPlaying),
                );
                row['pauseBefore'] = {
                  'playing': h.controller.isPlaying,
                  'buffering': h.controller.isBuffering,
                  'positionMs': (await h.player.position)!.inMilliseconds,
                };
              }
              if (kind.startsWith('body_pause')) {
                final before = h.commands.length;
                if (kind == 'body_pause_gesture') {
                  final center = t.getCenter(find.byType(VideoPlayer));
                  await t.tapAt(center);
                  await h.wait(70);
                  await t.tapAt(center);
                  await h.until(() => !h.controller.isPlayRequested);
                  await h.wait(150);
                  expect(find.byType(CircularProgressIndicator), findsNothing);
                  expect(find.byIcon(Icons.play_arrow), findsOneWidget);
                  row['pausedGestureUI'] = true;
                } else {
                  await h.drive(h.controller.pause());
                }
                row['pauseCommands'] = h.commands.sublist(before);
              }
              final paused =
                  h.controller.hasError ||
                      h.controller.videoPlayerControllerOrNull == null
                  ? null
                  : (await h.player.position);
              await f.control(group, 'good');
              if (h.controller.hasError) {
                row['recoveryMode'] = 'explicit_retry';
                await t.pump();
                await t.tap(find.text('点击重试'));
                await h.until(
                  () => h.controller.isInitialized && !h.controller.hasError,
                );
              } else {
                row['recoveryMode'] = 'automatic';
              }
              if (kind == 'body_pause_ready' || kind == 'body_pause_gesture') {
                final w = Stopwatch()..start();
                await h.until(() => !h.controller.isBuffering);
                row['readyAfterReleaseMs'] = w.elapsedMilliseconds;
                await h.wait(2000);
                row['afterPausedRecovery'] = {
                  'playing': h.controller.isPlaying,
                  'buffering': h.controller.isBuffering,
                  'positionMs': (await h.player.position)!.inMilliseconds,
                  'advanceMs': paused == null
                      ? null
                      : ((await h.player.position)! - paused).inMilliseconds,
                };
                expect(h.controller.isPlaying, false);
                expect(
                  ((await h.player.position)! - paused!).inMilliseconds.abs(),
                  lessThan(150),
                );
                if (kind == 'body_pause_gesture') {
                  await t.tap(find.byIcon(Icons.play_arrow));
                  await h.until(() => h.controller.isPlayRequested);
                  row['resumedThroughUI'] = true;
                } else {
                  await h.drive(h.controller.play());
                }
              } else if (kind == 'body_pause') {
                await h.wait(1000);
                expect(h.controller.isPlaying, false);
                if (paused != null) {
                  expect(
                    ((await h.player.position)! - paused).inMilliseconds.abs(),
                    lessThan(150),
                  );
                }
                await h.drive(h.controller.play());
              }
              await h.progress();
              row['recoveredRaster'] = await h.picture('recovered', save: true);
            }
            final closed = await h.close();
            if (closed.isNotEmpty) row['close'] = closed;
            row['serverAfterClose'] = await f.until(
              h,
              group,
              (s) => s['active'] == 0,
            );
            row['passed'] = true;
          } catch (e) {
            row['failureType'] = e.runtimeType.toString();
            if (h._hasController) {
              row['errorType'] = h.controller.errorType.name;
            }
            rethrow;
          } finally {
            await f.control(group, 'good');
            row['finalClose'] = await h.close();
            f.client.close(force: true);
            debugPrintSynchronously(
              'BRIGHTON_SINGLE_RESULT=${jsonEncode(row)}',
            );
          }
        }, timeout: const Timeout(Duration(minutes: 2)));
      }
    }
  }
  if (Platform.isAndroid && (suite == 'all' || suite == 'platform')) {
    testWidgets('single official explicit Android platform view', (t) async {
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
      final row = report('official_direct', 'explicit_platform_view');
      final h = _Single(
        t,
        identity(originals.first),
        'official_direct',
        row,
        platformView: true,
      );
      try {
        await h.start();
        await h.ready();
        await h.progress();
        debugPrintSynchronously('BRIGHTON_SINGLE_PLATFORM_SCREEN=initial');
        await h.wait(1500);
        await h.controls();
        debugPrintSynchronously('BRIGHTON_SINGLE_PLATFORM_SCREEN=playing');
        await h.wait(2500);
        await h.drive(h.controller.pause());
        debugPrintSynchronously('BRIGHTON_SINGLE_PLATFORM_SCREEN=paused');
        await h.wait(2500);
        await h.drive(h.controller.play());
        await h.progress();
        debugPrintSynchronously('BRIGHTON_SINGLE_PLATFORM_SCREEN=resumed');
        await h.wait(1500);
        row['passed'] = true;
      } finally {
        row['close'] = await h.close();
        debugPrintSynchronously('BRIGHTON_SINGLE_RESULT=${jsonEncode(row)}');
      }
    });
  }
}
