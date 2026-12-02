import 'dart:async';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';

const digest =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
Future<void> flush() async {
  for (var i = 0; i < 3; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

Map<String, Object?> raw(BrightonFrameRequest request, {double pts = 2000}) => {
  ...request.toJson(),
  'ptsMs': pts,
  'nativeUptimeMs': 1234.5,
  'evidence': 'texture_buffer_provided',
};
BrightonOutputFrame frame(BrightonFrameRequest request, {double pts = 2000}) =>
    BrightonOutputFrame.tryParse(raw(request, pts: pts))!;

void main() {
  test('native phases retain their PTS availability and original level', () {
    const r = BrightonFrameRequest(
      ticket: 1,
      resourceDigest: digest,
      sessionId: 1,
      generation: 1,
      operationId: 1,
      surfaceGeneration: 1,
      target: Duration(seconds: 2),
    );
    final metadata = BrightonOutputFrame.tryParse({
      ...raw(r),
      'evidence': 'video_frame_about_to_render',
    })!;
    expect(metadata.evidence, BrightonFrameEvidence.aboutToRender);
    expect(metadata.pts, const Duration(seconds: 2));
    final renderedRaw = {...raw(r), 'evidence': 'rendered_first_frame'}
      ..remove('ptsMs');
    final rendered = BrightonOutputFrame.tryParse(renderedRaw)!;
    expect(rendered.pts, isNull);
    expect(rendered.toJson().containsKey('ptsMs'), isFalse);
    expect(r.accepts(rendered), isTrue);
    // Custom sources can construct objects without using the wire parser.
    expect(
      r.accepts(
        BrightonOutputFrame(
          ticket: r.ticket,
          resourceDigest: r.resourceDigest,
          sessionId: r.sessionId,
          generation: r.generation,
          operationId: r.operationId,
          surfaceGeneration: r.surfaceGeneration,
          target: r.target,
          evidence: BrightonFrameEvidence.renderedFirstFrame,
          pts: const Duration(seconds: 2),
          nativeUptimeMs: 1234,
        ),
      ),
      isFalse,
    );
    expect(
      BrightonOutputFrame.tryParse({...renderedRaw, 'ptsMs': 2000}),
      isNull,
    );
    expect(
      BrightonOutputFrame.tryParse({
        ...renderedRaw,
        'evidence': 'video_frame_about_to_render',
      }),
      isNull,
    );
  });
  test(
    'render signal never satisfies or overwrites a PTS observation',
    () async {
      final source = _Source();
      final controller = _create(source);
      final received = <BrightonOutputFrame>[];
      controller.outputFrames.listen(received.add);
      controller.setFrameOutputActive(true);
      await controller.initialize();
      await flush();
      await controller.seekTo(const Duration(seconds: 4));
      final request = source.requests.last;
      final renderedRaw = {...raw(request), 'evidence': 'rendered_first_frame'}
        ..remove('ptsMs');
      final rendered = BrightonOutputFrame.tryParse(renderedRaw)!;
      source.events.add(rendered);
      await flush();
      expect(controller.lastOutputFrame, isNull);
      final metadata = BrightonOutputFrame.tryParse({
        ...raw(request, pts: 4010),
        'evidence': 'video_frame_about_to_render',
      })!;
      source.events.add(metadata);
      source.events.add(rendered);
      source.events.add(metadata);
      await flush();
      expect(received, [rendered, metadata]);
      expect(controller.lastOutputFrame, same(metadata));
      await controller.seekTo(const Duration(seconds: 6));
      source.events.add(rendered);
      source.events.add(metadata);
      await flush();
      expect(controller.lastOutputFrame, isNull);
      expect(received, hasLength(2));
      await controller.close();
      await source.events.close();
    },
  );
  test(
    'parser rejects invalid identity, timestamp and invented visible evidence',
    () {
      const r = BrightonFrameRequest(
        ticket: 1,
        resourceDigest: digest,
        sessionId: 1,
        generation: 1,
        operationId: 0,
        surfaceGeneration: 1,
      );
      for (final change in <String, Object?>{
        'resourceDigest': 'private-url',
        'ticket': 1.2,
        'ptsMs': double.nan,
        'nativeUptimeMs': double.infinity,
        'evidence': 'visibleVerified',
        'generation': -1,
        'targetMs': -3,
      }.entries) {
        expect(
          BrightonOutputFrame.tryParse({...raw(r), change.key: change.value}),
          isNull,
        );
      }
      expect(frame(r).toJson()['visibleFrameEvidence'], 'unavailable');
      expect(
        () => BrightonFrameBinding(source: _Source(), resourceDigest: 'url'),
        throwsArgumentError,
      );
    },
  );
  test(
    'fresh evidence is one-shot and rejects every mismatched context field',
    () async {
      final source = _Source();
      final controller = _create(source);
      final received = <BrightonOutputFrame>[];
      controller.outputFrames.listen(received.add);
      controller.setFrameOutputActive(true);
      await controller.initialize();
      await flush();
      final request = source.requests.last;
      for (final key in [
        'ticket',
        'sessionId',
        'generation',
        'operationId',
        'surfaceGeneration',
      ]) {
        source.events.add(
          BrightonOutputFrame.tryParse({
            ...raw(request),
            key: (raw(request)[key] as int) + 1,
          })!,
        );
      }
      source.events.add(
        BrightonOutputFrame.tryParse({
          ...raw(request),
          'resourceDigest': 'b' * 64,
        })!,
      );
      source.events.add(frame(request));
      source.events.add(frame(request));
      await flush();
      expect(received, hasLength(1));
      await controller.close();
      await source.events.close();
    },
  );
  test(
    'seek invalidates old frames and accepts only current target PTS',
    () async {
      final source = _Source();
      final controller = _create(source);
      final received = <BrightonOutputFrame>[];
      controller.outputFrames.listen(received.add);
      controller.setFrameOutputActive(true);
      await controller.initialize();
      await flush();
      final old = source.requests.last;
      await controller.seekTo(const Duration(seconds: 4));
      final target = source.requests.last;
      source.events.add(frame(old));
      source.events.add(frame(target, pts: 3000));
      source.events.add(frame(target, pts: 4010));
      await flush();
      expect(received, hasLength(1));
      expect(received.single.operationId, 1);
      expect(received.single.target, const Duration(seconds: 4));
      await controller.close();
      await source.events.close();
    },
  );
  test(
    'output detach/background and replacement discard prior output generation',
    () async {
      final source = _Source();
      final controller = _create(source);
      final received = <BrightonOutputFrame>[];
      controller.outputFrames.listen(received.add);
      controller.setFrameOutputActive(true);
      await controller.initialize();
      await flush();
      final old = source.requests.last;
      controller.setFrameOutputActive(false);
      source.events.add(frame(old));
      await flush();
      expect(received, isEmpty);
      controller.setFrameOutputActive(true);
      await flush();
      final current = source.requests.last;
      expect(current.surfaceGeneration, greaterThan(old.surfaceGeneration));
      source.events.add(frame(old));
      source.events.add(frame(current));
      await flush();
      expect(received, hasLength(1));
      await controller.close();
      source.events.add(frame(current));
      await flush();
      expect(received, hasLength(1));
      await source.events.close();
    },
  );
  test('unavailable evidence backend does not prevent playback', () async {
    final source = _Source()..available = false;
    final controller = _create(source);
    final received = <BrightonOutputFrame>[];
    controller.outputFrames.listen(received.add);
    controller.setFrameOutputActive(true);
    await controller.initialize();
    await controller.play();
    await flush();
    source.events.add(frame(source.requests.last));
    await flush();
    expect(received, isEmpty);
    expect(controller.isPlaying, isTrue);
    expect(controller.hasError, isFalse);
    await controller.close();
    await source.events.close();
  });
  test(
    'surface reattachment during queued seek uses the newest target and operation',
    () async {
      final source = _Source();
      final player = _Player()..seekGate = Completer<void>();
      final controller = _create(source, native: player);
      controller.setFrameOutputActive(true);
      await controller.initialize();
      final first = controller.seekTo(const Duration(seconds: 4));
      await flush();
      final last = controller.seekTo(const Duration(seconds: 8));
      controller.setFrameOutputActive(false);
      controller.setFrameOutputActive(true);
      await flush();
      expect(source.requests.last.target, const Duration(seconds: 8));
      expect(source.requests.last.operationId, 2);
      player.seekGate!.complete();
      await first;
      await last;
      await controller.close();
      await source.events.close();
    },
  );

  test(
    'a throwing optional evidence subscription does not fail playback',
    () async {
      final source = _Source()..throwWatch = true;
      final controller = _create(source);
      controller.setFrameOutputActive(true);
      await controller.initialize();
      await controller.play();
      expect(controller.isPlaying, isTrue);
      expect(controller.hasError, isFalse);
      expect(controller.lastOutputFrame, isNull);
      await controller.close();
      await source.events.close();
    },
  );

  test('late rejected arm cannot clear a newer valid request', () async {
    final source = _Source();
    final gate = Completer<bool>();
    source.gate = gate.future;
    final controller = _create(source);
    final received = <BrightonOutputFrame>[];
    controller.outputFrames.listen(received.add);
    controller.setFrameOutputActive(true);
    await controller.initialize();
    await flush();
    source.gate = null;
    controller.setFrameOutputActive(false);
    controller.setFrameOutputActive(true);
    await flush();
    final current = source.requests.last;
    gate.complete(false);
    await flush();
    source.events.add(frame(current));
    await flush();
    expect(received, hasLength(1));
    await controller.close();
    await source.events.close();
  });
}

BrightonVideoController _create(_Source source, {_Player? native}) =>
    BrightonVideoController(
      sourceUrl: 'https://cdn.example/v.mp4',
      playbackStrategy: BrightonPlaybackStrategy.directOnly,
      cacheAdapter: _Cache(),
      playerFactory: (uri, headers, type) => native ?? _Player(),
      frameBinding: BrightonFrameBinding(
        source: source,
        resourceDigest: digest,
      ),
    );

class _Source implements BrightonFrameSource {
  final events = StreamController<BrightonOutputFrame>.broadcast();
  final requests = <BrightonFrameRequest>[];
  bool available = true;
  bool throwWatch = false;
  Future<bool>? gate;
  @override
  Stream<BrightonOutputFrame> watch(Object player) {
    if (throwWatch) throw StateError('optional backend unavailable');
    return events.stream;
  }

  @override
  Future<bool> arm(Object player, BrightonFrameRequest r) async {
    requests.add(r);
    return gate ?? available;
  }

  @override
  Future<void> disarm(Object player, int ticket) async {}
}

class _Cache extends Fake implements VideoCacheAdapter {
  @override
  Future<bool> isCached(
    String original, {
    Map<String, String>? headers,
    bool checkFull = false,
  }) async => false;
}

class _Player extends VideoPlayerController {
  Completer<void>? seekGate;
  _Player() : super.networkUrl(Uri.parse('https://cdn.example/v.mp4'));
  @override
  int get playerId => 42;
  @override
  Future<void> initialize() async {
    value = VideoPlayerValue(
      duration: const Duration(seconds: 10),
      isInitialized: true,
    );
  }

  @override
  Future<void> setLooping(bool v) async {}
  @override
  Future<void> play() async {
    value = value.copyWith(isPlaying: true);
  }

  @override
  Future<void> pause() async {
    value = value.copyWith(isPlaying: false);
  }

  @override
  Future<void> seekTo(Duration p) async {
    await seekGate?.future;
    value = value.copyWith(position: p);
  }
}
