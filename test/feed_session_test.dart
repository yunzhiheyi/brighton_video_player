import 'dart:async';
import 'dart:convert';

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import 'engine/memory_transport.dart';

void main() {
  late Mp4RangeLoader loader;
  late FeedPrefetchCoordinator prefetch;
  late BrightonFeedSession session;
  final created = <_Controller>[];
  setUp(() {
    created.clear();
    loader = Mp4RangeLoader(transport: MemoryTransport());
    prefetch = FeedPrefetchCoordinator(loader);
    session = BrightonFeedSession(
      prefetch: prefetch,
      controllerFactory: (source) {
        final player = _Controller(source.uri.toString());
        created.add(player);
        return player;
      },
    );
  });
  tearDown(() async {
    await session.close();
    await prefetch.close();
    await loader.close();
  });
  test(
    'ready then cancellation emits one ready outcome and one deactivation',
    () async {
      final report = FeedActivationReport(session.events);
      final events = <FeedActivationEvent>[];
      session.events.listen(events.add);
      var done = false;
      session.eventsDone.then((_) => done = true);
      final activation = session.activate(memorySource());
      await activation.ready;
      expect(done, isFalse);
      activation.cancel();
      activation.cancel();
      await session.close();
      await session.eventsDone;
      final counts = report.snapshot()['activations']! as Map;
      expect(counts['requested'], 1);
      expect(counts['ready'], 1);
      expect(counts['cancelled'], 0);
      expect(counts['deactivatedAfterReady'], 1);
      expect(events.map((e) => e.type), [
        FeedActivationEventType.requested,
        FeedActivationEventType.ready,
        FeedActivationEventType.deactivated,
      ]);
      for (var i = 1; i < events.length; i++) {
        expect(events[i].elapsed, greaterThanOrEqualTo(events[i - 1].elapsed));
      }
      await report.close();
    },
  );
  test(
    'rapidly superseded requests are included as cancelled terminal outcomes',
    () async {
      final report = FeedActivationReport(session.events);
      session.activate(memorySource());
      session.activate(memorySource(id: 'b'));
      await session.activate(memorySource(id: 'c')).ready;
      await session.close();
      await session.eventsDone;
      final counts = report.snapshot()['activations']! as Map;
      expect(counts['requested'], 3);
      expect(counts['cancelled'], 2);
      expect(counts['readyRateAllRequests'], 1 / 3);
      expect(counts['pending'], 0);
      await report.close();
    },
  );
  test(
    'initialization timeout is terminal and late completion cannot become ready',
    () async {
      await session.close();
      final gate = Completer<void>();
      session = BrightonFeedSession(
        prefetch: prefetch,
        activationTimeout: const Duration(milliseconds: 20),
        controllerFactory: (source) {
          final player = _Controller(source.uri.toString())
            ..initializeGate = gate;
          created.add(player);
          return player;
        },
      );
      final report = FeedActivationReport(session.events);
      final activation = session.activate(memorySource());
      await expectLater(activation.ready, throwsA(isA<TimeoutException>()));
      gate.complete();
      await session.close();
      await session.eventsDone;
      final data = report.snapshot();
      expect((data['activations']! as Map)['timedOut'], 1);
      expect((data['activations']! as Map)['ready'], 0);
      expect(
        (data['retainedRecords']! as List).single['phase'],
        'initialization',
      );
      expect(created.single.plays, 0);
      await report.close();
    },
  );
  test(
    'factory exceptions are counted without exporting their signed URLs',
    () async {
      await session.close();
      session = BrightonFeedSession(
        prefetch: prefetch,
        controllerFactory: (_) =>
            throw StateError('https://cdn.example/private.mp4?token=secret'),
      );
      final report = FeedActivationReport(session.events);
      await expectLater(
        session.activate(memorySource()).ready,
        throwsStateError,
      );
      await session.close();
      await session.eventsDone;
      final data = report.snapshot();
      expect((data['activations']! as Map)['failed'], 1);
      expect(jsonEncode(data), isNot(contains('secret')));
      expect(jsonEncode(data), isNot(contains('https://')));
      await report.close();
    },
  );
  test(
    'a closed prefetch coordinator produces a failed handle rather than a pending request',
    () async {
      await prefetch.close();
      final report = FeedActivationReport(session.events);
      await expectLater(
        session.activate(memorySource()).ready,
        throwsStateError,
      );
      await session.close();
      await session.eventsDone;
      expect((report.snapshot()['activations']! as Map)['failed'], 1);
      expect(
        (report.snapshot()['retainedRecords']! as List).single['phase'],
        'prefetch',
      );
      await report.close();
    },
  );
  test(
    'an error reported after play does not count as a ready activation',
    () async {
      await session.close();
      session = BrightonFeedSession(
        prefetch: prefetch,
        controllerFactory: (source) =>
            _Controller(source.uri.toString())..failAfterPlay = true,
      );
      final report = FeedActivationReport(session.events);
      await expectLater(
        session.activate(memorySource()).ready,
        throwsStateError,
      );
      await session.close();
      await session.eventsDone;
      expect((report.snapshot()['activations']! as Map)['ready'], 0);
      expect(
        (report.snapshot()['retainedRecords']! as List).single['phase'],
        'playback',
      );
      await report.close();
    },
  );
  test(
    'an activation can be cancelled before creating a native player',
    () async {
      final activation = session.activate(memorySource());
      activation.cancel();
      expect(await activation.ready, isNull);
      await Future<void>.delayed(Duration.zero);
      expect(created, isEmpty);
    },
  );
  test(
    'rapid swipes publish only the final source and one audio owner',
    () async {
      final first = session.activate(memorySource());
      final second = session.activate(memorySource(id: 'b'));
      final last = session.activate(memorySource(id: 'c'));
      expect(await first.ready, isNull);
      expect(await second.ready, isNull);
      final player = await last.ready;
      expect(created, hasLength(1));
      expect(player!.sourceUrl, memorySource(id: 'c').uri.toString());
      expect(session.controller, same(player));
      expect(created.single.plays, 1);
    },
  );
  test(
    'handoff waits for the previous native release before creating another player',
    () async {
      await session.activate(memorySource()).ready;
      final release = Completer<void>();
      created.single.releaseGate = release;
      final second = session.activate(memorySource(id: 'b'));
      await Future<void>.delayed(Duration.zero);
      expect(created, hasLength(1));
      expect(session.controller, isNull);
      release.complete();
      await second.ready;
      expect(created, hasLength(2));
      expect(created.first.isDisposed, isTrue);
      expect(created.last.plays, 1);
    },
  );
  test(
    'cancelling during initialization suppresses late play and installation',
    () async {
      final gate = Completer<void>();
      await session.close();
      session = BrightonFeedSession(
        prefetch: prefetch,
        controllerFactory: (source) {
          final player = _Controller(source.uri.toString())
            ..initializeGate = gate;
          created.add(player);
          return player;
        },
      );
      final activation = session.activate(memorySource());
      await Future<void>.delayed(Duration.zero);
      activation.cancel();
      expect(await activation.ready, isNull);
      gate.complete();
      await Future<void>.delayed(Duration.zero);
      expect(created.single.plays, 0);
      expect(created.single.isDisposed, isTrue);
      expect(session.controller, isNull);
    },
  );
  test(
    'wrong-source factories fail instead of publishing the wrong video',
    () async {
      await session.close();
      session = BrightonFeedSession(
        prefetch: prefetch,
        controllerFactory: (_) => _Controller('https://cdn.example/wrong.mp4'),
      );
      await expectLater(
        session.activate(memorySource()).ready,
        throwsArgumentError,
      );
      expect(session.controller, isNull);
    },
  );
  test('failed native release blocks the next audio owner', () async {
    await session.activate(memorySource()).ready;
    final gate = Completer<void>();
    created.single.releaseGate = gate;
    final next = session.activate(memorySource(id: 'b'));
    final rejected = expectLater(next.ready, throwsStateError);
    gate.completeError(StateError('native disposal failed'));
    await rejected;
    expect(created, hasLength(1));
    expect(session.controller, isNull);
    await expectLater(session.close(), throwsStateError);
    session = BrightonFeedSession(
      prefetch: prefetch,
      controllerFactory: (source) => _Controller(source.uri.toString()),
    );
  });
  test(
    'access expiring during preparation prevents play and records access failure',
    () async {
      var now = DateTime.utc(2026, 11, 28);
      final localLoader = Mp4RangeLoader(
        transport: MemoryTransport(),
        now: () => now,
      );
      final localPrefetch = FeedPrefetchCoordinator(localLoader);
      final gate = Completer<void>();
      final started = Completer<void>();
      final player = _Controller(memorySource().uri.toString())
        ..initializeGate = gate;
      final localSession = BrightonFeedSession(
        prefetch: localPrefetch,
        controllerFactory: (_) {
          started.complete();
          return player;
        },
      );
      final report = FeedActivationReport(localSession.events);
      final source = MediaSource(
        key: memorySource().key,
        uri: memorySource().uri,
        accessExpiresAt: now.add(const Duration(seconds: 1)),
      );
      try {
        final activation = localSession.activate(source);
        final rejected = expectLater(
          activation.ready,
          throwsA(isA<MediaAccessExpired>()),
        );
        await started.future;
        now = now.add(const Duration(seconds: 2));
        gate.complete();
        await rejected;
        await localSession.close();
        await localSession.eventsDone;
        expect(player.plays, 0);
        expect(
          (report.snapshot()['retainedRecords']! as List).single['phase'],
          'access',
        );
      } finally {
        if (!gate.isCompleted) gate.complete();
        await localSession.close();
        await report.close();
        await localPrefetch.close();
        await localLoader.close();
      }
    },
  );

  test(
    'startup fallback waits for recovery before reporting readiness',
    () async {
      await session.close();
      final gate = Completer<void>();
      final player = _RecoveringController(memorySource().uri.toString(), gate);
      session = BrightonFeedSession(
        prefetch: prefetch,
        controllerFactory: (_) => player,
      );
      final activation = session.activate(memorySource());
      await player.recoveryStarted.future;
      expect(activation.outcome, isNull);
      expect(session.controller, isNull);
      gate.complete();
      expect(await activation.ready, same(player));
      expect(activation.outcome, FeedActivationEventType.ready);
      expect(player.plays, 1);
    },
  );
  test(
    'cancellation during startup fallback suppresses late installation',
    () async {
      await session.close();
      final gate = Completer<void>();
      final player = _RecoveringController(memorySource().uri.toString(), gate);
      session = BrightonFeedSession(
        prefetch: prefetch,
        controllerFactory: (_) => player,
      );
      final activation = session.activate(memorySource());
      await player.recoveryStarted.future;
      activation.cancel();
      expect(await activation.ready, isNull);
      gate.complete();
      await session.close();
      expect(session.controller, isNull);
      expect(player.isDisposed, isTrue);
      expect(activation.outcome, FeedActivationEventType.cancelled);
    },
  );
}

class _Controller extends BrightonVideoController {
  _Controller(String url) : super(sourceUrl: url);
  Completer<void>? initializeGate;
  Completer<void>? releaseGate;
  int plays = 0;
  bool failAfterPlay = false;
  @override
  bool get hasError => failAfterPlay && plays > 0;
  @override
  bool get isInitialized => true;
  @override
  Future<void> initialize() async {
    await initializeGate?.future;
  }

  @override
  Future<void> play() async {
    plays++;
  }

  @override
  Future<void> close() async {
    dispose();
    await releaseGate?.future;
  }
}

class _RecoveringController extends _Controller {
  _RecoveringController(super.url, this.gate);
  final Completer<void> gate;
  final recoveryStarted = Completer<void>();
  bool recovering = false;
  @override
  bool get isRecovering => recovering;
  @override
  bool get isInitialized => !recovering;
  @override
  Future<void> initialize() async {
    if (!recovering) return;
    recoveryStarted.complete();
    await gate.future;
    recovering = false;
  }

  @override
  Future<void> play() async {
    await super.play();
    recovering = true;
  }
}
