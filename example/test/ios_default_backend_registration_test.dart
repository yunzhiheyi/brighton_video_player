import 'dart:async';

import 'package:brighton_native_android/brighton_native_android.dart'
    as android_native;
import 'package:brighton_native_avfoundation/brighton_native_avfoundation.dart'
    as ios_native;
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_example/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

class _SentinelVideoPlayerPlatform extends VideoPlayerPlatform {
  @override
  Future<void> init() async {}

  @override
  Future<int?> create(DataSource dataSource) async => 1;

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async => 1;

  @override
  Future<void> dispose(int playerId) async {}

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> play(int playerId) async {}

  @override
  Future<void> pause(int playerId) async {}

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<void> seekTo(int playerId, Duration position) async {}

  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => const Stream.empty();

  @override
  Widget buildView(int playerId) => const SizedBox.shrink();

  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      const SizedBox.shrink();
}

class _FakeRotatedPlatform extends VideoPlayerPlatform {
  final Map<int, StreamController<VideoEvent>> _events = {};
  int _nextId = 1;
  int playCount = 0;
  int pauseCount = 0;

  @override
  Future<void> init() async {}

  @override
  Future<int?> create(DataSource dataSource) => createWithOptions(
    VideoCreationOptions(
      dataSource: dataSource,
      viewType: VideoViewType.textureView,
    ),
  );

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    final id = _nextId++;
    var initializedSent = false;
    late final StreamController<VideoEvent> controller;
    controller = StreamController<VideoEvent>.broadcast(
      onListen: () {
        if (initializedSent) return;
        initializedSent = true;
        scheduleMicrotask(() {
          if (!controller.isClosed) {
            controller.add(
              VideoEvent(
                eventType: VideoEventType.initialized,
                duration: const Duration(milliseconds: 4600),
                // Matches brighton_native_avfoundation's orthogonal texture contract:
                // -90 deg (270 CW) matrix on a 1920x1080 track reports portrait
                // presentation size 1080x1920 + rotationCorrection 270.
                size: const Size(1080, 1920),
                rotationCorrection: 270,
              ),
            );
          }
        });
      },
    );
    _events[id] = controller;
    return id;
  }

  @override
  Future<void> dispose(int playerId) async {
    await _events.remove(playerId)?.close();
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> play(int playerId) async {
    playCount++;
    _events[playerId]?.add(
      VideoEvent(
        eventType: VideoEventType.isPlayingStateUpdate,
        isPlaying: true,
      ),
    );
  }

  @override
  Future<void> pause(int playerId) async {
    pauseCount++;
    _events[playerId]?.add(
      VideoEvent(
        eventType: VideoEventType.isPlayingStateUpdate,
        isPlaying: false,
      ),
    );
  }

  @override
  Future<void> setVolume(int playerId, double volume) async {}

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<void> seekTo(int playerId, Duration position) async {}

  @override
  Future<Duration> getPosition(int playerId) async =>
      const Duration(milliseconds: 2100);

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) =>
      _events[playerId]?.stream ?? const Stream.empty();

  @override
  Widget buildView(int playerId) => const SizedBox.expand();

  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      const SizedBox.expand();
}

void main() {
  late VideoPlayerPlatform originalPlatform;

  setUp(() {
    originalPlatform = VideoPlayerPlatform.instance;
  });

  tearDown(() {
    VideoPlayerPlatform.instance = originalPlatform;
  });

  test(
    'registerDefaultBrightonVideoBackend registers Brighton AVFoundation on iOS by default',
    () {
      final sentinel = _SentinelVideoPlayerPlatform();
      VideoPlayerPlatform.instance = sentinel;

      registerDefaultBrightonVideoBackend(isAndroid: false, isIOS: true);

      expect(
        VideoPlayerPlatform.instance,
        isA<ios_native.AVFoundationVideoPlayer>(),
      );
      expect(
        (VideoPlayerPlatform.instance as ios_native.AVFoundationVideoPlayer)
            .supportsStartPositionHeader,
        isTrue,
      );
    },
  );

  test(
    'registerDefaultBrightonVideoBackend keeps Brighton Media3 on Android by default',
    () {
      final sentinel = _SentinelVideoPlayerPlatform();
      VideoPlayerPlatform.instance = sentinel;

      registerDefaultBrightonVideoBackend(isAndroid: true, isIOS: false);

      expect(
        VideoPlayerPlatform.instance,
        isA<android_native.AndroidVideoPlayer>(),
      );
    },
  );

  test(
    'registerDefaultBrightonVideoBackend leaves non-mobile platform untouched',
    () {
      final sentinel = _SentinelVideoPlayerPlatform();
      VideoPlayerPlatform.instance = sentinel;

      registerDefaultBrightonVideoBackend(isAndroid: false, isIOS: false);

      expect(VideoPlayerPlatform.instance, same(sentinel));
    },
  );

  testWidgets(
    'rotated 270deg portrait texture renders upright in Feed and survives background/foreground',
    (tester) async {
      final fake = _FakeRotatedPlatform();
      VideoPlayerPlatform.instance = fake;

      final pool = BrightonFeedPrewarmPool<String>(
        itemKeyBuilder: (item) => item,
        preloadAhead: 0,
        preloadBehind: 0,
        controllerBuilder: (item, autoPlay) => BrightonVideoController(
          sourceUrl: 'https://cdn.example/$item.mp4',
          autoPlay: autoPlay,
          loop: true,
          playbackStrategy: BrightonPlaybackStrategy.directOnly,
        ),
      );

      await pool.setItems(const ['item7']);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 390,
              height: 844,
              child: BrightonPrewarmFeedView<String>(
                pool: pool,
                fit: BoxFit.contain,
                overlayBuilder: (_, _, _, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        ),
      );

      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }

      final active = pool.activeController!;
      expect(active.isInitialized, isTrue);
      expect(active.videoPlayerControllerOrNull?.value.rotationCorrection, 270);
      expect(
        active.videoPlayerControllerOrNull?.value.size,
        const Size(1080, 1920),
      );
      expect(
        active.videoPlayerControllerOrNull?.value.aspectRatio,
        closeTo(1080 / 1920, 0.001),
      );

      final rotatedBox = tester.widget<RotatedBox>(find.byType(RotatedBox));
      expect(rotatedBox.quarterTurns, 3);

      // Background -> foreground lifecycle pauses and resumes cleanly.
      final playsBeforeBackground = fake.playCount;
      final pausesBeforeBackground = fake.pauseCount;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(milliseconds: 50));
      expect(fake.pauseCount, greaterThan(pausesBeforeBackground));

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(fake.playCount, greaterThan(playsBeforeBackground));
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => pool.close());
      await tester.pump();
    },
  );
}
