import 'dart:async';

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';

const _url = 'https://example.com/video.mp4?token=private';
final _proxy = Uri.parse('http://127.0.0.1:9999/video.mp4');

void main() {
  test(
    'an expired media grant cannot bypass authorization through origin fallback',
    () async {
      final loader = Mp4RangeLoader(transport: DartIoRangeTransport());
      final proxy = Mp4LoopbackProxy(loader);
      final source = MediaSource(
        key: ResourceKey(
          tenant: 'test',
          permissionScope: 'private',
          contentId: 'expired',
          assetVersion: 'v1',
        ),
        uri: Uri.parse(_url),
        accessExpiresAt: DateTime.utc(2000),
      );
      var creates = 0;
      final controller = BrightonVideoController(
        sourceUrl: _url,
        playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
        cacheAdapter: RangeVideoCacheAdapter(
          source: source,
          loader: loader,
          proxy: proxy,
        ),
        playerFactory: (uri, headers, type) {
          creates++;
          return _Player();
        },
      );
      await controller.initialize();
      expect(creates, 0);
      expect(controller.errorType, BrightonVideoErrorType.permission);
      await controller.close();
      await proxy.close();
      await loader.close();
    },
  );
  test(
    'local gateway credentials are stripped while origin fallback retains them',
    () async {
      const headers = {'Authorization': 'Bearer test'};
      final controller = BrightonVideoController(
        sourceUrl: _url,
        httpHeaders: headers,
        playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
        cacheAdapter: _PlaybackHeadersCache(),
        playerFactory: (uri, actual, type) {
          if (uri == _proxy) {
            expect(actual, isEmpty);
            return _Player(initializeError: StateError('proxy failed'));
          }
          expect(actual, headers);
          return _Player();
        },
      );
      await controller.initialize();
      expect(controller.isUsingLocalProxy, isFalse);
      await controller.close();
    },
  );
  test('awaitable close waits for native disposal and is shared', () async {
    final gate = Completer<void>();
    final player = _SlowReleasePlayer(gate);
    final controller = _controller(player);
    await controller.initialize();
    final closing = controller.close();
    expect(controller.close(), same(closing));
    var closed = false;
    closing.then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, isFalse);
    gate.complete();
    await closing;
    expect(player.disposeCalls, 1);
  });
  test(
    'periodic progress keeps legacy listeners but does not rebuild presentation chrome',
    () async {
      final player = _Player();
      final controller = _controller(player, autoPlay: true);
      await controller.initialize();
      await controller.refreshCacheState();
      var legacy = 0, presentation = 0;
      controller.addListener(() => legacy++);
      controller.presentation.addListener(() => presentation++);
      player.value = player.value.copyWith(
        position: const Duration(seconds: 1),
      );
      await Future<void>.delayed(const Duration(milliseconds: 170));
      expect(legacy, greaterThan(0));
      expect(presentation, 0);
      await controller.pause();
      expect(presentation, greaterThan(0));
      controller.dispose();
    },
  );

  test('paused seek completion is not playback output evidence', () async {
    final player = _Player();
    final controller = _controller(player);
    await controller.initialize();
    await controller.seekTo(const Duration(seconds: 20));
    expect(controller.hasPlaybackProgress, isFalse);
    await controller.play();
    expect(controller.hasPlaybackProgress, isFalse);
    player.value = player.value.copyWith(position: const Duration(seconds: 21));
    expect(controller.hasPlaybackProgress, isTrue);
    controller.dispose();
  });

  test(
    'disposing a controller revokes only its playback adapter once',
    () async {
      final adapter = _LeaseCache();
      final controller = BrightonVideoController(
        sourceUrl: _url,
        cacheAdapter: adapter,
      );
      controller.dispose();
      controller.dispose();
      expect(adapter.released, 1);
    },
  );
  test(
    'initialization is shared and cache scanning cannot block startup',
    () async {
      final scan = Completer<bool>();
      final adapter = _Cache(scan: scan);
      final player = _Player(initializeGate: Completer<void>());
      var creates = 0;
      final controller = BrightonVideoController(
        sourceUrl: _url,
        cacheAdapter: adapter,
        playerFactory: (uri, headers, type) {
          creates++;
          return player;
        },
      );
      final first = controller.initialize();
      expect(controller.initialize(), same(first));
      await player.initializationStarted.future;
      expect(creates, 1);
      expect(adapter.cacheChecks, 0);
      expect(adapter.resolveCalls, 0);
      player.initializeGate!.complete();
      await first;
      expect(controller.isInitialized, isTrue);
      scan.complete(false);
      await controller.refreshCacheState();
      await controller.initialize();
      expect(creates, 1);
      controller.dispose();
      await Future<void>.value();
      expect(player.disposeCalls, 1);
    },
  );

  test('a local full-cache hint selects the proxy without a scan', () async {
    final adapter = _HintCache();
    final uris = <Uri>[];
    final controller = BrightonVideoController(
      sourceUrl: _url,
      cacheAdapter: adapter,
      playerFactory: (uri, headers, type) {
        uris.add(uri);
        return _Player();
      },
    );
    await controller.initialize();
    expect(uris, [_proxy]);
    expect(adapter.resolveCalls, 1);
    controller.dispose();
  });

  test('directOnly bypasses the adapter even with a cache hint', () async {
    final adapter = _HintCache();
    final controller = BrightonVideoController(
      sourceUrl: _url,
      cacheAdapter: adapter,
      playbackStrategy: BrightonPlaybackStrategy.directOnly,
      playerFactory: (uri, headers, type) {
        expect(uri, Uri.parse(_url));
        return _Player();
      },
    );
    await controller.initialize();
    expect(adapter.resolveCalls, 0);
    controller.dispose();
  });

  test(
    'proxy initialization failure falls back once and releases both players',
    () async {
      final proxy = _Player(initializeError: StateError('proxy failed'));
      final origin = _Player();
      final created = <Uri>[];
      final controller = BrightonVideoController(
        sourceUrl: _url,
        autoPlay: true,
        playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
        cacheAdapter: _Cache(),
        playerFactory: (uri, headers, type) {
          created.add(uri);
          return uri == _proxy ? proxy : origin;
        },
      );
      await controller.initialize();
      expect(created, [_proxy, Uri.parse(_url)]);
      expect(proxy.disposeCalls, 1);
      expect(controller.isUsingLocalProxy, isFalse);
      expect(controller.isPlaying, isTrue);
      controller.dispose();
      await Future<void>.value();
      expect(origin.disposeCalls, 1);
    },
  );

  test(
    'disposing during initialization prevents installation and fallback',
    () async {
      final gate = Completer<void>();
      final player = _Player(initializeGate: gate);
      var creates = 0;
      final controller = BrightonVideoController(
        sourceUrl: _url,
        playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
        cacheAdapter: _Cache(),
        playerFactory: (uri, headers, type) {
          creates++;
          return player;
        },
      );
      final initialization = controller.initialize();
      await player.initializationStarted.future;
      controller.dispose();
      gate.complete();
      await initialization;
      expect(creates, 1);
      expect(controller.isInitialized, isFalse);
      expect(player.disposeCalls, 1);
    },
  );

  test('proxy timeout releases late native creation and uses origin', () async {
    final gate = Completer<void>();
    final proxy = _Player(initializeGate: gate);
    final controller = BrightonVideoController(
      sourceUrl: _url,
      playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
      proxyTimeout: Duration.zero,
      cacheAdapter: _Cache(),
      playerFactory: (uri, headers, type) => uri == _proxy ? proxy : _Player(),
    );
    await controller.initialize();
    expect(controller.isInitialized, isTrue);
    expect(controller.isUsingLocalProxy, isFalse);
    gate.complete();
    await Future<void>.delayed(Duration.zero);
    expect(proxy.disposeCalls, 1);
    controller.dispose();
  });

  test(
    'play and seek requested before preparation survive initialization',
    () async {
      final player = _Player();
      final controller = _controller(player);
      await controller.play();
      await controller.seekTo(const Duration(seconds: 25));
      await controller.initialize();
      expect(player.value.position, const Duration(seconds: 25));
      expect(player.value.isPlaying, isTrue);
      controller.dispose();
    },
  );

  test('pause during auto-play initialization wins', () async {
    final gate = Completer<void>();
    final player = _Player(initializeGate: gate);
    final controller = _controller(player, autoPlay: true);
    final initialization = controller.initialize();
    await player.initializationStarted.future;
    await controller.pause();
    gate.complete();
    await initialization;
    expect(player.value.isPlaying, isFalse);
    controller.dispose();
  });

  test(
    'runtime fallback restores settings and uses latest seek and pause',
    () async {
      final gate = Completer<void>();
      final proxy = _Player();
      final origin = _Player(initializeGate: gate);
      final controller = BrightonVideoController(
        sourceUrl: _url,
        autoPlay: true,
        playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
        cacheAdapter: _Cache(),
        playerFactory: (uri, headers, type) => uri == _proxy ? proxy : origin,
      );
      await controller.initialize();
      proxy.value = proxy.value.copyWith(
        position: const Duration(seconds: 17),
        volume: 0.3,
        playbackSpeed: 1.5,
      );
      proxy.value = VideoPlayerValue.erroneous('proxy connection lost');
      await origin.initializationStarted.future;
      controller.seekTo(const Duration(seconds: 20));
      final seek = controller.seekTo(const Duration(seconds: 65));
      await controller.pause();
      gate.complete();
      await seek;
      expect(origin.value.position, const Duration(seconds: 65));
      expect(origin.value.volume, 0.3);
      expect(origin.value.playbackSpeed, 1.5);
      expect(origin.value.isPlaying, isFalse);
      expect(controller.hasError, isFalse);
      expect(proxy.disposeCalls, 1);
      controller.dispose();
    },
  );

  test('a stale resume probe cannot replace a newer origin recovery', () async {
    final probe = Completer<bool>();
    final proxy = _Player();
    final origin = _Player(initializeGate: Completer<void>());
    var creates = 0;
    final adapter = _Cache(recovery: probe);
    final controller = BrightonVideoController(
      sourceUrl: _url,
      playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
      cacheAdapter: adapter,
      playerFactory: (uri, headers, type) {
        creates++;
        return uri == _proxy ? proxy : origin;
      },
    );
    await controller.initialize();
    final resume = controller.recoverAfterResume();
    expect(controller.recoverAfterResume(), same(resume));
    await Future<void>.delayed(Duration.zero);
    proxy.value = VideoPlayerValue.erroneous('proxy failed');
    await origin.initializationStarted.future;
    probe.complete(true);
    await resume;
    origin.initializeGate!.complete();
    await controller.seekTo(const Duration(seconds: 10));
    expect(creates, 2);
    expect(controller.isUsingLocalProxy, isFalse);
    controller.dispose();
  });

  test(
    'seek coalesces queued targets and repairs stale native play state',
    () async {
      final gate = Completer<void>();
      final player = _Player(
        seekGate: gate,
        restoreOldPlayStateAfterSeek: true,
      );
      final controller = _controller(player, autoPlay: true);
      await controller.initialize();
      final first = controller.seekTo(const Duration(seconds: 10));
      controller.seekTo(const Duration(seconds: 20));
      await player.seekStarted.future;
      controller.seekTo(const Duration(seconds: 40));
      final last = controller.seekTo(const Duration(seconds: 70));
      expect(last, same(first));
      await controller.pause();
      gate.complete();
      await last;
      expect(player.seeks, [
        const Duration(seconds: 20),
        const Duration(seconds: 70),
      ]);
      expect(player.value.isPlaying, isFalse);
      expect(player.value.position, const Duration(seconds: 70));
      controller.dispose();
    },
  );

  test('pause wins while a native play command is still pending', () async {
    final gate = Completer<void>();
    final player = _Player(playGate: gate);
    final controller = _controller(player);
    await controller.initialize();
    final playing = controller.play();
    await player.playStarted.future;
    final pausing = controller.pause();
    gate.complete();
    await Future.wait([playing, pausing]);
    expect(player.value.isPlaying, isFalse);
    controller.dispose();
  });

  test(
    'pause during completed-video rewind prevents accidental restart',
    () async {
      final gate = Completer<void>();
      final player = _Player(seekGate: gate);
      final controller = _controller(player);
      await controller.initialize();
      player.value = player.value.copyWith(
        isCompleted: true,
        position: player.value.duration,
      );
      final play = controller.play();
      await player.seekStarted.future;
      await controller.pause();
      gate.complete();
      await play;
      expect(player.value.isPlaying, isFalse);
      expect(player.value.position, Duration.zero);
      controller.dispose();
    },
  );

  test(
    'seek targets are clamped and final diagnostics identify the newest request',
    () async {
      final player = _Player();
      final controller = _controller(player);
      final events = <BrightonPlaybackEvent>[];
      final subscription = controller.events.listen(events.add);
      await controller.initialize();
      await controller.seekTo(const Duration(seconds: -5));
      await controller.seekTo(const Duration(seconds: 200));
      await Future<void>.delayed(Duration.zero);
      expect(player.seeks, [Duration.zero, const Duration(seconds: 90)]);
      final completed = events
          .where((e) => e.type == BrightonPlaybackEventType.seekCompleted)
          .last;
      expect(completed.operationId, 2);
      expect(completed.position, const Duration(seconds: 90));
      controller.dispose();
      await subscription.cancel();
    },
  );

  test(
    'diagnostics are monotonic and initialization does not claim a visible frame',
    () async {
      final player = _Player();
      final controller = _controller(player, autoPlay: true);
      final events = <BrightonPlaybackEvent>[];
      final subscription = controller.events.listen(events.add);
      await controller.initialize();
      await Future<void>.delayed(Duration.zero);
      expect(
        events.map((e) => e.type),
        contains(BrightonPlaybackEventType.nativeReady),
      );
      expect(
        events.where(
          (e) => e.type == BrightonPlaybackEventType.playbackProgressObserved,
        ),
        isEmpty,
      );
      player.value = player.value.copyWith(
        position: const Duration(milliseconds: 30),
      );
      await Future<void>.delayed(Duration.zero);
      expect(
        events.where(
          (e) => e.type == BrightonPlaybackEventType.playbackProgressObserved,
        ),
        hasLength(1),
      );
      for (var i = 1; i < events.length; i++) {
        expect(events[i].elapsed, greaterThanOrEqualTo(events[i - 1].elapsed));
      }
      controller.dispose();
      await subscription.cancel();
    },
  );
  test('a seek enqueued by a completion listener is not lost', () async {
    final player = _Player();
    final controller = _controller(player);
    await controller.initialize();
    var queued = false;
    controller.addListener(() {
      if (!queued && player.seeks.isNotEmpty) {
        queued = true;
        controller.seekTo(const Duration(seconds: 55));
      }
    });
    await controller.seekTo(const Duration(seconds: 15));
    expect(player.value.position, const Duration(seconds: 55));
    controller.dispose();
  });

  test('preparation does not duplicate an earlier seek operation id', () async {
    final player = _Player();
    final controller = _controller(player);
    final events = <BrightonPlaybackEvent>[];
    final subscription = controller.events.listen(events.add);
    await controller.seekTo(const Duration(seconds: 12));
    await controller.initialize();
    await Future<void>.delayed(Duration.zero);
    final requests = events.where(
      (e) => e.type == BrightonPlaybackEventType.seekRequested,
    );
    final completions = events.where(
      (e) => e.type == BrightonPlaybackEventType.seekCompleted,
    );
    expect(requests, hasLength(1));
    expect(completions.single.operationId, requests.single.operationId);
    controller.dispose();
    await subscription.cancel();
  });

  test(
    'disposing during recovery stops subsequent native configuration',
    () async {
      final gate = Completer<void>();
      final proxy = _Player();
      final origin = _Player(volumeGate: gate);
      final controller = BrightonVideoController(
        sourceUrl: _url,
        playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
        cacheAdapter: _Cache(),
        playerFactory: (uri, headers, type) => uri == _proxy ? proxy : origin,
      );
      await controller.initialize();
      proxy.value = VideoPlayerValue.erroneous('proxy failed');
      await origin.volumeStarted.future;
      final recovering = controller.seekTo(const Duration(seconds: 20));
      controller.dispose();
      gate.complete();
      await recovering;
      expect(origin.seeks, isEmpty);
      expect(origin.speedChanges, 0);
      expect(origin.disposeCalls, 1);
    },
  );
}

BrightonVideoController _controller(_Player player, {bool autoPlay = false}) =>
    BrightonVideoController(
      sourceUrl: _url,
      autoPlay: autoPlay,
      cacheAdapter: _Cache(),
      playerFactory: (uri, headers, type) => player,
    );

class _Player extends VideoPlayerController {
  _Player({
    this.initializeGate,
    this.initializeError,
    this.seekGate,
    this.playGate,
    this.volumeGate,
    this.restoreOldPlayStateAfterSeek = false,
  }) : super.networkUrl(Uri.parse(_url));

  final Completer<void>? initializeGate;
  final Object? initializeError;
  final Completer<void>? seekGate;
  final Completer<void>? playGate;
  final Completer<void>? volumeGate;
  final volumeStarted = Completer<void>();
  int speedChanges = 0;
  final bool restoreOldPlayStateAfterSeek;
  final initializationStarted = Completer<void>();
  final seekStarted = Completer<void>();
  final playStarted = Completer<void>();
  final seeks = <Duration>[];
  int disposeCalls = 0;

  @override
  Future<void> initialize() async {
    initializationStarted.complete();
    if (initializeGate != null) await initializeGate!.future;
    if (initializeError != null) throw initializeError!;
    if (disposeCalls > 0) return;
    value = const VideoPlayerValue(
      duration: Duration(seconds: 90),
      isInitialized: true,
      size: Size(1280, 720),
    );
  }

  @override
  Future<void> setLooping(bool looping) async {
    value = value.copyWith(isLooping: looping);
  }

  @override
  Future<void> setVolume(double volume) async {
    volumeStarted.complete();
    if (volumeGate != null) await volumeGate!.future;
    if (disposeCalls > 0) return;
    value = value.copyWith(volume: volume);
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    speedChanges++;
    value = value.copyWith(playbackSpeed: speed);
  }

  @override
  Future<void> play() async {
    if (!playStarted.isCompleted) playStarted.complete();
    if (playGate != null) await playGate!.future;
    value = value.copyWith(isPlaying: true);
  }

  @override
  Future<void> pause() async {
    value = value.copyWith(isPlaying: false);
  }

  @override
  Future<void> seekTo(Duration position) async {
    seeks.add(position);
    final wasPlaying = value.isPlaying;
    if (!seekStarted.isCompleted) seekStarted.complete();
    if (seekGate != null) await seekGate!.future;
    value = value.copyWith(
      position: position,
      isCompleted: false,
      isPlaying: restoreOldPlayStateAfterSeek ? wasPlaying : value.isPlaying,
    );
  }

  // Tests control completion after disposal to exercise the controller's guards.
  @override
  Future<void> dispose() async {
    disposeCalls++;
    await super.dispose();
  }
}

class _Cache implements VideoCacheAdapter, VideoCacheLifecycleAdapter {
  _Cache({this.scan, this.recovery});
  final Completer<bool>? scan;
  final Completer<bool>? recovery;
  int cacheChecks = 0;
  int resolveCalls = 0;
  @override
  Future<bool> recoverIfNeeded() async =>
      recovery == null ? false : recovery!.future;
  @override
  Future<void> init() async {}
  @override
  Future<Uri> resolvePlayableUri(
    String original, {
    Map<String, String>? headers,
    bool? preferProxy,
  }) async {
    resolveCalls++;
    return preferProxy == true ? _proxy : Uri.parse(original);
  }

  @override
  Future<bool> isCached(
    String original, {
    Map<String, String>? headers,
    bool checkFull = false,
  }) async {
    cacheChecks++;
    return scan == null ? false : scan!.future;
  }

  @override
  Future<void> downloadInBackground(
    String original, {
    Map<String, String>? headers,
  }) async {}
  @override
  Future<void> preCache(
    String original, {
    Map<String, String>? headers,
    bool downloadNow = true,
  }) async {}
  @override
  Future<void> removeCache(String original, {bool singleFile = false}) async {}
}

class _HintCache extends _Cache implements VideoCachePlaybackHint {
  @override
  bool hasFullCacheHint(String original, {Map<String, String>? headers}) =>
      true;
}

class _LeaseCache extends _Cache implements VideoCachePlaybackLease {
  int released = 0;
  @override
  Future<void> releasePlayback() async {
    released++;
  }
}

class _SlowReleasePlayer extends _Player {
  _SlowReleasePlayer(this.gate);
  final Completer<void> gate;
  @override
  Future<void> dispose() async {
    await gate.future;
    await super.dispose();
  }
}

class _PlaybackHeadersCache extends _Cache
    implements VideoCachePlaybackHeaders {
  @override
  Map<String, String> playbackHeaders(
    Uri uri,
    Map<String, String> originHeaders,
  ) => uri == _proxy ? const {} : originHeaders;
}
