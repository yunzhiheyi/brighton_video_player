import 'dart:async';

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_platform_interface/brighton_video_player_platform_interface.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

class _RecordingStartPosPlatform extends VideoPlayerPlatform
    implements BrightonStartPositionCapablePlatform {
  _RecordingStartPosPlatform({this.capable = true});

  final bool capable;
  final Map<String, List<Map<String, String>>> headersByUri = {};
  final Map<String, List<Duration>> seeksByUri = {};
  final Map<int, String> _uriById = {};
  final Map<int, Duration> _positionById = {};
  final Map<int, StreamController<VideoEvent>> _events = {};
  int _nextId = 1;

  @override
  bool get supportsStartPositionHeader => capable;

  @override
  Future<void> init() async {}

  @override
  Future<void> dispose(int playerId) async {
    _uriById.remove(playerId);
    _positionById.remove(playerId);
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
    final uri = options.dataSource.uri ?? '';
    final headers = Map<String, String>.from(options.dataSource.httpHeaders);
    headersByUri.putIfAbsent(uri, () => []).add(headers);
    _uriById[id] = uri;

    final rawStart = headers[brightonStartPositionHeader];
    final parsedMs = rawStart == null ? null : int.tryParse(rawStart);
    _positionById[id] = (capable && parsedMs != null && parsedMs > 0)
        ? Duration(milliseconds: parsedMs)
        : Duration.zero;

    var sent = false;
    late final StreamController<VideoEvent> controller;
    controller = StreamController<VideoEvent>.broadcast(
      onListen: () {
        if (sent) return;
        sent = true;
        scheduleMicrotask(() {
          if (!controller.isClosed) {
            controller.add(
              VideoEvent(
                eventType: VideoEventType.initialized,
                duration: const Duration(seconds: 72),
                size: const Size(1920, 1080),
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
    _positionById[playerId] = position;
    final uri = _uriById[playerId] ?? '';
    seeksByUri.putIfAbsent(uri, () => []).add(position);
  }

  void setReportedPositionForUri(String uri, Duration position) {
    for (final entry in _uriById.entries) {
      if (entry.value == uri) {
        _positionById[entry.key] = position;
      }
    }
  }

  @override
  Future<Duration> getPosition(int playerId) async =>
      _positionById[playerId] ?? Duration.zero;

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

String _uriFor(String id) =>
    Uri(scheme: 'https', host: 'example.com', path: '/$id.mp4').toString();

Future<void> _settleMicrotasks() async {
  for (var i = 0; i < 8; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _waitUntil(
  bool Function() condition, {
  Duration timeout = const Duration(milliseconds: 500),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('BrightonFeedPrewarmPool iOS recreated neighbor native start-position', () {
    late VideoPlayerPlatform originalPlatform;

    setUp(() {
      originalPlatform = VideoPlayerPlatform.instance;
    });

    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      VideoPlayerPlatform.instance = originalPlatform;
    });

    test(
      '8->9->10->9->8 on iOS prepares recreated behind neighbor with saved native start position and skips post-init seek',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        final platform = _RecordingStartPosPlatform(capable: true);
        VideoPlayerPlatform.instance = platform;

        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 1,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: _uriFor(item),
            autoPlay: autoPlay,
            loop: true,
            playbackStrategy: BrightonPlaybackStrategy.directOnly,
          ),
        );

        try {
          await pool.setItems(const ['item8', 'item9', 'item10']);
          await _settleMicrotasks();

          // Leave 8 -> 9 with saved position 34133ms (item8 stays paused in behind slot).
          const savedTarget = Duration(milliseconds: 34133);
          pool.activate(1, outgoingPositionOverride: savedTarget);
          await _settleMicrotasks();
          // Existing paused item8 must not be recreated or re-seeked on 8 -> 9.
          expect(platform.headersByUri[_uriFor('item8')], hasLength(1));
          expect(platform.seeksByUri[_uriFor('item8')] ?? const [], isEmpty);

          // 9 -> 10 evicts item8 from the [ahead=1, behind=1] window.
          pool.activate(2);
          await _settleMicrotasks();
          expect(pool.controllerAt(0), isNull);

          // 10 -> 9 recreates item8 as a paused behind neighbor: must pass
          // X-Brighton-Start-Position-Ms: 34133 before native initialize.
          pool.activate(1);
          await _settleMicrotasks();
          final recreatedItem8 = pool.controllerAt(0)!;
          expect(recreatedItem8.isInitialized, isTrue);
          expect(recreatedItem8.nativeStartPositionTarget, savedTarget);
          expect(recreatedItem8.nativeStartPositionApplied, isTrue);
          expect(recreatedItem8.position, savedTarget);
          expect(platform.headersByUri[_uriFor('item8')], hasLength(2));
          expect(
            platform
                .headersByUri[_uriFor('item8')]!
                .last[brightonStartPositionHeader],
            '34133',
          );
          expect(platform.seeksByUri[_uriFor('item8')] ?? const [], isEmpty);

          // 9 -> 8 activates item8 without issuing a redundant seekTo.
          pool.activate(0);
          await _settleMicrotasks();
          expect(pool.activeController, same(recreatedItem8));
          expect(recreatedItem8.isPlayRequested, isTrue);
          expect(recreatedItem8.position, savedTarget);
          expect(platform.seeksByUri[_uriFor('item8')] ?? const [], isEmpty);
        } finally {
          await pool.close();
        }
      },
    );

    test(
      'Android recreated neighbor slots do not pre-seed native start position (preserves Android R33)',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        final platform = _RecordingStartPosPlatform(capable: true);
        VideoPlayerPlatform.instance = platform;

        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 1,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: _uriFor(item),
            autoPlay: autoPlay,
            loop: true,
            playbackStrategy: BrightonPlaybackStrategy.directOnly,
          ),
        );

        try {
          await pool.setItems(const ['item8', 'item9', 'item10']);
          await _settleMicrotasks();

          const savedTarget = Duration(milliseconds: 34133);
          pool.activate(1, outgoingPositionOverride: savedTarget);
          await _settleMicrotasks();
          pool.activate(2);
          await _settleMicrotasks();
          expect(pool.controllerAt(0), isNull);

          // 10 -> 9 on Android recreates behind neighbor at 0 (no StartPos header).
          pool.activate(1);
          await _settleMicrotasks();
          expect(
            platform.headersByUri[_uriFor('item8')]!.last.containsKey(
              brightonStartPositionHeader,
            ),
            isFalse,
          );
        } finally {
          await pool.close();
        }
      },
    );

    test(
      'non-capable platform on iOS never pre-seeks recreated neighbor slots',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        final platform = _RecordingStartPosPlatform(capable: false);
        VideoPlayerPlatform.instance = platform;

        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 1,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: _uriFor(item),
            autoPlay: autoPlay,
            loop: true,
            playbackStrategy: BrightonPlaybackStrategy.directOnly,
          ),
        );

        try {
          await pool.setItems(const ['item8', 'item9', 'item10']);
          await _settleMicrotasks();

          const savedTarget = Duration(milliseconds: 34133);
          pool.activate(1, outgoingPositionOverride: savedTarget);
          await _settleMicrotasks();
          pool.activate(2);
          await _settleMicrotasks();
          pool.activate(1);
          await _settleMicrotasks();

          expect(
            platform.headersByUri[_uriFor('item8')]!.last.containsKey(
              brightonStartPositionHeader,
            ),
            isFalse,
          );
          expect(platform.seeksByUri[_uriFor('item8')] ?? const [], isEmpty);
        } finally {
          await pool.close();
        }
      },
    );

    test(
      'iOS mid-video restore holds neighbor warmup and L1 prefetch past single static frame and stale reused progress until fresh playback advance, and cancels cleanly on rapid swipe or pause',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        final platform = _RecordingStartPosPlatform(capable: true);
        VideoPlayerPlatform.instance = platform;
        final frameSource = _PoolFakeFrameSource();
        final prefetched = <String>[];
        var allowPrefetch = false;

        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 1,
          dataPrefetchDelay: const Duration(milliseconds: 10),
          dataPrefetchAhead: 2,
          dataPrefetcher: (item, token) async {
            if (!allowPrefetch) {
              throw StateError('defer prefetch until return phase');
            }
            if (!token.isCancelled) prefetched.add(item);
          },
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: _uriFor(item),
            autoPlay: autoPlay,
            loop: true,
            playbackStrategy: BrightonPlaybackStrategy.directOnly,
            frameBinding: item == 'item8'
                ? BrightonFrameBinding(
                    source: frameSource,
                    resourceDigest: 'b' * 64,
                  )
                : null,
          ),
        );

        try {
          await pool.setItems(const [
            'item7',
            'item8',
            'item9',
            'item10',
          ], initialIndex: 1);
          await _settleMicrotasks();

          // Simulate genuine playback on item8 first so its reused controller
          // carries stale hasPlaybackProgress == true across 8 -> 9 -> 8.
          final initial8 = pool.activeController!;
          final initialVp8 = initial8.videoPlayerControllerOrNull!;
          platform.setReportedPositionForUri(
            _uriFor('item8'),
            const Duration(milliseconds: 41107),
          );
          initialVp8.value = initialVp8.value.copyWith(
            isPlaying: true,
            position: const Duration(milliseconds: 41107),
          );
          await _settleMicrotasks();
          expect(initial8.hasPlaybackProgress, isTrue);

          // Leave 8 -> 9 with saved mid-video position, evicting item7.
          const savedTarget = Duration(milliseconds: 41107);
          pool.activate(2, outgoingPositionOverride: savedTarget);
          await _settleMicrotasks();
          expect(pool.controllerAt(0), isNull);
          final item7CreatesBefore =
              platform.headersByUri[_uriFor('item7')]?.length ?? 0;
          prefetched.clear();
          allowPrefetch = true;

          // Return 9 -> 8 (mid-video restore on reused controller with stale
          // hasPlaybackProgress == true): emitting a single static target frame
          // must NOT release neighbor item7 or L1 data prefetch yet.
          pool.activate(1);
          final active8 = pool.activeController!;
          expect(active8, same(initial8));
          expect(active8.hasPlaybackProgress, isTrue);
          active8.setFrameOutputActive(true);
          await _settleMicrotasks();
          final req = frameSource.lastRequest;
          if (req != null) {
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
                pts: const Duration(milliseconds: 41100),
                nativeUptimeMs: 1200,
              ),
            );
          }
          await _settleMicrotasks();
          expect(
            platform.headersByUri[_uriFor('item7')]?.length ?? 0,
            item7CreatesBefore,
          );
          expect(prefetched, isEmpty);

          // A tiny backward keyframe snap (41100ms < 41107ms) must NOT count as
          // forward playback advance.
          final vp = active8.videoPlayerControllerOrNull!;
          vp.value = vp.value.copyWith(
            isPlaying: true,
            position: const Duration(milliseconds: 41100),
          );
          await _settleMicrotasks();
          expect(
            platform.headersByUri[_uriFor('item7')]?.length ?? 0,
            item7CreatesBefore,
          );
          expect(prefetched, isEmpty);

          // Once active item8 genuinely advances past its baseline position,
          // neighbor item7 and L1 prefetch proceed immediately.
          platform.setReportedPositionForUri(
            _uriFor('item8'),
            const Duration(milliseconds: 41350),
          );
          vp.value = vp.value.copyWith(
            isPlaying: true,
            position: const Duration(milliseconds: 41350),
          );
          await _settleMicrotasks();
          expect(
            platform.headersByUri[_uriFor('item7')]?.length ?? 0,
            item7CreatesBefore + 1,
          );
          expect(pool.controllerAt(0)?.isInitialized, isTrue);
          expect(prefetched, contains('item9'));

          // Rapid swipe-away 8 -> 9 -> 8 -> 9 before fresh progress must cancel
          // pending item7 warmup cleanly without creating a stale player.
          pool.activate(2, outgoingPositionOverride: savedTarget);
          await _settleMicrotasks();
          final item7BeforeRapid =
              platform.headersByUri[_uriFor('item7')]?.length ?? 0;
          pool.activate(1);
          await Future<void>.delayed(const Duration(milliseconds: 20));
          pool.activate(2);
          await _settleMicrotasks();
          expect(
            platform.headersByUri[_uriFor('item7')]?.length ?? 0,
            item7BeforeRapid,
          );

          // Pausing active item8 during restore releases the gate cleanly.
          pool.activate(1);
          await _settleMicrotasks();
          expect(
            platform.headersByUri[_uriFor('item7')]?.length ?? 0,
            item7BeforeRapid,
          );
          await pool.activeController!.pause();
          await _settleMicrotasks();
          expect(
            platform.headersByUri[_uriFor('item7')]?.length ?? 0,
            item7BeforeRapid + 1,
          );

          // Background + foreground while paused keeps active paused cleanly.
          pool.setForeground(false);
          pool.setForeground(true);
          await _settleMicrotasks();
          expect(pool.activeController!.isPlayRequested, isFalse);
        } finally {
          await pool.close();
          await frameSource.close();
        }
      },
    );

    test(
      'iOS local-proxy mid-video restore holds neighbor warmup until active builds 4s buffer headroom and never stalls near EOF',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        final platform = _RecordingStartPosPlatform(capable: true);
        VideoPlayerPlatform.instance = platform;
        const proxyAdapter = _FakeLoopbackProxyAdapter();

        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 1,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: _uriFor(item),
            autoPlay: autoPlay,
            loop: true,
            playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
            cacheAdapter: proxyAdapter,
          ),
        );

        try {
          await pool.setItems(const [
            'item7',
            'item8',
            'item9',
            'item10',
          ], initialIndex: 1);
          await _settleMicrotasks();

          // Leave 8 -> 9 -> 10 -> 9 so item8 is recreated as an iOS proxy slot
          // with saved mid-video target 54042ms.
          const savedTarget = Duration(milliseconds: 54042);
          pool.activate(2, outgoingPositionOverride: savedTarget);
          await _settleMicrotasks();
          pool.activate(3);
          await _settleMicrotasks();
          pool.activate(2);
          await _settleMicrotasks();
          final item7CreatesBefore =
              platform.headersByUri[_proxyUriFor('item7')]?.length ?? 0;

          // Return 9 -> 8: active item8 advances to 54123ms (+81ms) with only
          // 2.15s buffered ahead (matching p47 at 10:43:12.989). Neighbor item7
          // must still wait so it cannot starve item8's cache reads.
          pool.activate(1);
          await _settleMicrotasks();
          final active8 = pool.activeController!;
          expect(active8.isUsingLocalProxy, isTrue);
          final vp = active8.videoPlayerControllerOrNull!;
          platform.setReportedPositionForUri(
            _proxyUriFor('item8'),
            const Duration(milliseconds: 54123),
          );
          vp.value = vp.value.copyWith(
            isPlaying: true,
            position: const Duration(milliseconds: 54123),
            buffered: <DurationRange>[
              DurationRange(
                const Duration(milliseconds: 53998),
                const Duration(milliseconds: 56276),
              ),
            ],
          );
          await _settleMicrotasks();
          expect(active8.hasPlaybackProgress, isTrue);
          expect(
            platform.headersByUri[_proxyUriFor('item7')]?.length ?? 0,
            item7CreatesBefore,
          );

          // Once active item8 builds >= 4s buffer headroom (54123 -> 58500ms),
          // neighbor item7 starts warming as soon as the 150ms progress
          // notification throttle delivers the updated buffered ranges.
          vp.value = vp.value.copyWith(
            buffered: <DurationRange>[
              DurationRange(
                const Duration(milliseconds: 53998),
                const Duration(milliseconds: 58500),
              ),
            ],
          );
          await _waitUntil(
            () =>
                (platform.headersByUri[_proxyUriFor('item7')]?.length ?? 0) >=
                    item7CreatesBefore + 1 &&
                pool.controllerAt(0)?.isInitialized == true,
          );
          expect(
            platform.headersByUri[_proxyUriFor('item7')]?.length ?? 0,
            item7CreatesBefore + 1,
          );
          expect(pool.controllerAt(0)?.isInitialized, isTrue);

          // Near-EOF restore (remaining < 4s): clamped headroom must release
          // neighbor warmup without waiting for 4s beyond EOF.
          const nearEofTarget = Duration(milliseconds: 71200);
          pool.activate(2, outgoingPositionOverride: nearEofTarget);
          await _settleMicrotasks();
          final item7BeforeEof =
              platform.headersByUri[_proxyUriFor('item7')]?.length ?? 0;
          pool.activate(1);
          await _settleMicrotasks();
          final vpEof = pool.activeController!.videoPlayerControllerOrNull!;
          platform.setReportedPositionForUri(
            _proxyUriFor('item8'),
            const Duration(milliseconds: 71350),
          );
          vpEof.value = vpEof.value.copyWith(
            isPlaying: true,
            position: const Duration(milliseconds: 71350),
            buffered: <DurationRange>[
              DurationRange(
                const Duration(milliseconds: 71000),
                const Duration(milliseconds: 72000),
              ),
            ],
          );
          await _waitUntil(
            () =>
                (platform.headersByUri[_proxyUriFor('item7')]?.length ?? 0) >=
                item7BeforeEof + 1,
          );
          expect(
            platform.headersByUri[_proxyUriFor('item7')]?.length ?? 0,
            item7BeforeEof + 1,
          );
        } finally {
          await pool.close();
        }
      },
    );
  });
}

String _proxyUriFor(String id) => Uri(
  scheme: 'http',
  host: '127.0.0.1',
  port: 43210,
  path: '/$id.mp4',
).toString();

class _FakeLoopbackProxyAdapter extends DirectVideoCacheAdapter {
  const _FakeLoopbackProxyAdapter();

  @override
  Future<Uri> resolvePlayableUri(
    String original, {
    Map<String, String>? headers,
    bool? preferProxy,
  }) async {
    final parsed = Uri.parse(original);
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: 43210,
      path: parsed.path,
    );
  }
}

class _PoolFakeFrameSource implements BrightonFrameSource {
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
