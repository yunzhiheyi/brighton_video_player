import 'dart:async';

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
// Exercise the real, pinned video_player controller above a gated backend.
// ignore: depend_on_referenced_packages
import 'package:video_player_platform_interface/video_player_platform_interface.dart'
    as backend;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final gateSeek in [false, true]) {
    for (final intent in ['replay', 'twice', 'pause', 'seek', 'close']) {
      test('EOF ${gateSeek ? 'seek' : 'pause'} pending: $intent', () async {
        final previous = backend.VideoPlayerPlatform.instance;
        final platform = _Platform(gateSeek: gateSeek);
        backend.VideoPlayerPlatform.instance = platform;
        final controller = BrightonVideoController(
          sourceUrl: 'https://example.com/video.mp4',
          autoPlay: true,
          playbackStrategy: BrightonPlaybackStrategy.directOnly,
          cacheAdapter: _Cache(),
        );
        Future<void>? replay, secondReplay, seek;
        try {
          await controller.initialize();
          expect(controller.hasError, false);
          await _flush();
          platform.holdCompletion = true;
          platform.position = _Platform.duration;
          platform.events.add(
            backend.VideoEvent(eventType: backend.VideoEventType.completed),
          );
          await platform.blocked.future;
          expect(controller.isCompleted, true);
          replay = controller.play();
          await _flush();
          if (intent == 'twice') secondReplay = controller.play();
          if (intent == 'pause') await controller.pause();
          if (intent == 'seek') {
            seek = controller.seekTo(const Duration(seconds: 5));
            await _flush();
          }
          if (intent == 'close') await controller.close();
          platform.gate.complete();
          await replay;
          if (secondReplay != null) await secondReplay;
          if (seek != null) await seek;
          await _flush();
          if (intent == 'close') {
            expect(platform.playAfterClose, false);
          } else {
            expect(
              platform.position,
              intent == 'seek' ? const Duration(seconds: 5) : Duration.zero,
            );
            expect(controller.isCompleted, false);
            expect(platform.playing, intent != 'pause');
            expect(controller.hasError, false);
          }
        } finally {
          if (!platform.gate.isCompleted) platform.gate.complete();
          if (replay != null) await replay;
          if (secondReplay != null) await secondReplay;
          if (seek != null) await seek;
          await controller.close();
          await platform.events.close();
          backend.VideoPlayerPlatform.instance = previous;
        }
      });
    }
  }
}

Future<void> _flush() async {
  for (var i = 0; i < 4; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class _Platform extends backend.VideoPlayerPlatform {
  _Platform({required this.gateSeek});
  static const duration = Duration(seconds: 16);
  final bool gateSeek;
  final events = StreamController<backend.VideoEvent>();
  final blocked = Completer<void>();
  final gate = Completer<void>();
  var holdCompletion = false;
  var position = Duration.zero;
  var playing = false, closed = false, playAfterClose = false;
  @override
  Future<void> init() async {}
  @override
  Future<int?> createWithOptions(backend.VideoCreationOptions options) async {
    events.add(
      backend.VideoEvent(
        eventType: backend.VideoEventType.initialized,
        duration: duration,
        size: const Size(720, 1280),
      ),
    );
    return 1;
  }

  @override
  Stream<backend.VideoEvent> videoEventsFor(int playerId) => events.stream;
  @override
  Future<void> pause(int playerId) async {
    playing = false;
    if (holdCompletion && !gateSeek) {
      holdCompletion = false;
      blocked.complete();
      await gate.future;
    }
  }

  @override
  Future<void> play(int playerId) async {
    playAfterClose |= closed;
    playing = true;
  }

  @override
  Future<void> seekTo(int playerId, Duration target) async {
    if (holdCompletion && gateSeek && target == duration) {
      holdCompletion = false;
      blocked.complete();
      await gate.future;
    }
    if (!closed) position = target;
  }

  @override
  Future<Duration> getPosition(int playerId) async => position;
  @override
  Future<void> setLooping(int playerId, bool looping) async {}
  @override
  Future<void> setVolume(int playerId, double volume) async {}
  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}
  @override
  Future<void> dispose(int playerId) async {
    closed = true;
  }
}

class _Cache implements VideoCacheAdapter {
  @override
  Future<void> init() async {}
  @override
  Future<bool> isCached(
    String original, {
    Map<String, String>? headers,
    bool checkFull = false,
  }) async => false;
  @override
  Future<Uri> resolvePlayableUri(
    String original, {
    Map<String, String>? headers,
    bool? preferProxy,
  }) async => Uri.parse(original);
  @override
  Future<void> preCache(
    String original, {
    Map<String, String>? headers,
    bool downloadNow = true,
  }) async {}
  @override
  Future<void> downloadInBackground(
    String original, {
    Map<String, String>? headers,
  }) async {}
  @override
  Future<void> removeCache(String original, {bool singleFile = false}) async {}
}
