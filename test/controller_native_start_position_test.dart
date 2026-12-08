import 'dart:async';

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_platform_interface/brighton_video_player_platform_interface.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

class _RecordingVideoPlayerPlatform extends VideoPlayerPlatform {
  _RecordingVideoPlayerPlatform({
    this.preparedPosition = Duration.zero,
    this.duration = const Duration(seconds: 72),
  });

  Duration preparedPosition;
  final Duration duration;
  final List<Map<String, String>> receivedHeaders = [];
  final List<Duration> seekCalls = [];
  final Map<int, StreamController<VideoEvent>> _events = {};
  int _nextId = 1;

  @override
  Future<void> init() async {}

  @override
  Future<void> dispose(int playerId) async {
    await _events.remove(playerId)?.close();
  }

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
    receivedHeaders.add(
      Map<String, String>.from(options.dataSource.httpHeaders),
    );
    // Initialization can arrive before the controller subscribes.
    final stream = StreamController<VideoEvent>();
    _events[id] = stream;
    scheduleMicrotask(() {
      if (!stream.isClosed) {
        stream.add(
          VideoEvent(
            eventType: VideoEventType.initialized,
            duration: duration,
            size: const Size(1280, 720),
          ),
        );
      }
    });
    return id;
  }

  @override
  Future<void> setLooping(int playerId, bool looping) async {}

  @override
  Future<void> play(int playerId) async {
    _events[playerId]?.add(
      VideoEvent(
        eventType: VideoEventType.isPlayingStateUpdate,
        isPlaying: true,
      ),
    );
  }

  @override
  Future<void> pause(int playerId) async {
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
  Future<void> seekTo(int playerId, Duration position) async {
    seekCalls.add(position);
  }

  @override
  Future<Duration> getPosition(int playerId) async => preparedPosition;

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) =>
      _events[playerId]?.stream ?? const Stream<VideoEvent>.empty();

  @override
  Widget buildView(int playerId) => const SizedBox.shrink();

  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      const SizedBox.shrink();

  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {}
}

class _CapableVideoPlayerPlatform extends _RecordingVideoPlayerPlatform
    implements BrightonStartPositionCapablePlatform {
  _CapableVideoPlayerPlatform({super.preparedPosition, super.duration});

  @override
  bool get supportsStartPositionHeader => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('BrightonVideoController native start-position capability gating', () {
    late VideoPlayerPlatform originalPlatform;

    setUp(() {
      originalPlatform = VideoPlayerPlatform.instance;
    });

    tearDown(() {
      VideoPlayerPlatform.instance = originalPlatform;
    });

    test(
      'never forwards X-Brighton-Start-Position-Ms or skips exact seekTo on non-capable platforms',
      () async {
        final stockPlatform = _RecordingVideoPlayerPlatform(
          preparedPosition: const Duration(milliseconds: 33465),
        );
        VideoPlayerPlatform.instance = stockPlatform;

        final controller = BrightonVideoController(
          sourceUrl: 'https://cdn.example/item8.mp4',
          autoPlay: false,
        );
        expect(controller.isNativeStartPositionSupported, isFalse);

        unawaited(controller.seekTo(const Duration(milliseconds: 33465)));
        await controller.initialize();

        expect(stockPlatform.receivedHeaders, hasLength(1));
        expect(
          stockPlatform.receivedHeaders.single.containsKey(
            brightonStartPositionHeader,
          ),
          isFalse,
        );
        expect(stockPlatform.seekCalls, [const Duration(milliseconds: 33465)]);
        expect(controller.nativeStartPositionTarget, isNull);
        expect(controller.nativeStartPositionApplied, isFalse);

        await controller.close();
      },
    );

    test(
      'sends X-Brighton-Start-Position-Ms and skips redundant post-init seekTo when capable platform prepares at target',
      () async {
        final capablePlatform = _CapableVideoPlayerPlatform(
          preparedPosition: const Duration(milliseconds: 33465),
        );
        VideoPlayerPlatform.instance = capablePlatform;

        final controller = BrightonVideoController(
          sourceUrl: 'https://cdn.example/item8.mp4',
          autoPlay: false,
        );
        expect(controller.isNativeStartPositionSupported, isTrue);

        unawaited(controller.seekTo(const Duration(milliseconds: 33465)));
        await controller.initialize();

        expect(capablePlatform.receivedHeaders, hasLength(1));
        expect(
          capablePlatform.receivedHeaders.single[brightonStartPositionHeader],
          '33465',
        );
        expect(capablePlatform.seekCalls, isEmpty);
        expect(
          controller.nativeStartPositionTarget,
          const Duration(milliseconds: 33465),
        );
        expect(controller.nativeStartPositionApplied, isTrue);
        expect(controller.position, const Duration(milliseconds: 33465));

        await controller.close();
      },
    );

    test(
      'falls back to explicit seekTo when capable platform prepares at 0 instead of requested start position',
      () async {
        final capablePlatform = _CapableVideoPlayerPlatform(
          preparedPosition: Duration.zero,
        );
        VideoPlayerPlatform.instance = capablePlatform;

        final controller = BrightonVideoController(
          sourceUrl: 'https://cdn.example/item8.mp4',
          autoPlay: false,
        );

        unawaited(controller.seekTo(const Duration(milliseconds: 33465)));
        await controller.initialize();

        expect(
          capablePlatform.receivedHeaders.single[brightonStartPositionHeader],
          '33465',
        );
        expect(capablePlatform.seekCalls, [
          const Duration(milliseconds: 33465),
        ]);
        expect(
          controller.nativeStartPositionTarget,
          const Duration(milliseconds: 33465),
        );
        expect(controller.nativeStartPositionApplied, isFalse);

        await controller.close();
      },
    );

    test(
      'play() immediately after native start-position keeps position anchored until real progress arrives and clears on seekTo(0)',
      () async {
        const target = Duration(milliseconds: 34133);
        final capablePlatform = _CapableVideoPlayerPlatform(
          preparedPosition: target,
        );
        VideoPlayerPlatform.instance = capablePlatform;

        final controller = BrightonVideoController(
          sourceUrl: Uri(
            scheme: 'https',
            host: 'cdn.example',
            path: '/item8.mp4',
          ).toString(),
          autoPlay: false,
          loop: true,
        );

        unawaited(controller.seekTo(target));
        await controller.initialize();
        expect(controller.nativeStartPositionApplied, isTrue);
        expect(controller.position, target);

        // play() fires isPlayingStateUpdate while VideoPlayerController.value.position is still 0.
        await controller.play();
        await Future<void>.delayed(Duration.zero);
        expect(controller.isPlaying, isTrue);
        expect(controller.position, target);
        expect(controller.hasPlaybackProgress, isFalse);

        // First real position poll advances cleanly past the anchor.
        final vp = controller.videoPlayerControllerOrNull!;
        vp.value = vp.value.copyWith(
          position: const Duration(milliseconds: 34633),
        );
        expect(controller.position, const Duration(milliseconds: 34633));
        expect(controller.hasPlaybackProgress, isTrue);

        // Explicit seekTo(0) must never remain pinned to the previous anchor.
        await controller.seekTo(Duration.zero);
        vp.value = vp.value.copyWith(position: Duration.zero);
        expect(controller.position, Duration.zero);

        await controller.close();
      },
    );

    test(
      'short looping clip preserves genuine wrap to 0 and near-EOF native start loop progress',
      () async {
        const nearEof = Duration(milliseconds: 3500);
        final capablePlatform = _CapableVideoPlayerPlatform(
          preparedPosition: nearEof,
          duration: const Duration(seconds: 4),
        );
        VideoPlayerPlatform.instance = capablePlatform;

        final controller = BrightonVideoController(
          sourceUrl: Uri(
            scheme: 'https',
            host: 'cdn.example',
            path: '/short-loop.mp4',
          ).toString(),
          autoPlay: false,
          loop: true,
        );

        unawaited(controller.seekTo(nearEof));
        await controller.initialize();
        await controller.play();
        await Future<void>.delayed(Duration.zero);
        expect(controller.position, nearEof);
        expect(controller.hasPlaybackProgress, isFalse);

        // Looping wrap past EOF to 150ms must release anchor and count as progress.
        final vp = controller.videoPlayerControllerOrNull!;
        vp.value = vp.value.copyWith(
          position: const Duration(milliseconds: 150),
        );
        expect(controller.position, const Duration(milliseconds: 150));
        expect(controller.hasPlaybackProgress, isTrue);

        // Subsequent wrap from near EOF to exact Duration.zero must report 0.
        vp.value = vp.value.copyWith(
          position: const Duration(milliseconds: 3800),
        );
        vp.value = vp.value.copyWith(position: Duration.zero);
        expect(controller.position, Duration.zero);

        await controller.close();
      },
    );

    test(
      'accepts iOS textureBufferProvided evidence matching target PTS to clear hasUnrenderedSeek before playhead polling while rejecting frame-0 PTS',
      () async {
        const target = Duration(milliseconds: 40808);
        final capablePlatform = _CapableVideoPlayerPlatform(
          preparedPosition: target,
        );
        VideoPlayerPlatform.instance = capablePlatform;
        final frameSource = _FakeIosTextureFrameSource();

        final controller = BrightonVideoController(
          sourceUrl: Uri(
            scheme: 'https',
            host: 'cdn.example',
            path: '/item8-frame.mp4',
          ).toString(),
          autoPlay: false,
          loop: true,
          frameBinding: BrightonFrameBinding(
            source: frameSource,
            resourceDigest: 'a' * 64,
          ),
        );

        unawaited(controller.seekTo(target));
        await controller.initialize();
        expect(controller.nativeStartPositionApplied, isTrue);
        expect(controller.hasUnrenderedSeek, isTrue);

        // Activate output (simulating swipeCommit to warmed behind neighbor).
        controller.setFrameOutputActive(true);
        await Future<void>.delayed(Duration.zero);
        final req = frameSource.lastRequest!;
        expect(req.target, target);

        // Frame-0 PTS must be rejected for a 40808ms restore target.
        frameSource.emit(
          BrightonOutputFrame(
            evidence: BrightonFrameEvidence.textureBufferProvided,
            ticket: req.ticket,
            resourceDigest: req.resourceDigest,
            sessionId: req.sessionId,
            generation: req.generation,
            operationId: req.operationId,
            surfaceGeneration: req.surfaceGeneration,
            target: req.target,
            pts: Duration.zero,
            nativeUptimeMs: 1000,
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(controller.hasUnrenderedSeek, isTrue);

        // Re-arm and emit the warmed target frame (PTS 40792ms).
        controller.setFrameOutputActive(false);
        controller.setFrameOutputActive(true);
        await Future<void>.delayed(Duration.zero);
        final req2 = frameSource.lastRequest!;
        frameSource.emit(
          BrightonOutputFrame(
            evidence: BrightonFrameEvidence.textureBufferProvided,
            ticket: req2.ticket,
            resourceDigest: req2.resourceDigest,
            sessionId: req2.sessionId,
            generation: req2.generation,
            operationId: req2.operationId,
            surfaceGeneration: req2.surfaceGeneration,
            target: req2.target,
            pts: const Duration(milliseconds: 40792),
            nativeUptimeMs: 1050,
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(controller.hasUnrenderedSeek, isFalse);
        expect(
          controller.renderedPosition,
          const Duration(milliseconds: 40792),
        );

        await controller.close();
        await frameSource.close();
      },
    );
  });
}

class _FakeIosTextureFrameSource implements BrightonFrameSource {
  final _controller = StreamController<BrightonOutputFrame>.broadcast();
  BrightonFrameRequest? lastRequest;

  @override
  Future<bool> arm(Object player, BrightonFrameRequest request) async {
    lastRequest = request;
    return true;
  }

  @override
  Future<void> disarm(Object player, int throughTicket) async {}

  @override
  Stream<BrightonOutputFrame> watch(Object player) => _controller.stream;

  void emit(BrightonOutputFrame frame) => _controller.add(frame);

  Future<void> close() => _controller.close();
}
