import 'dart:async';
import 'dart:convert';

import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_example/playback_checks.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../test/engine/memory_transport.dart';

void main() {
  late Mp4RangeLoader loader;
  late FeedPrefetchCoordinator prefetch;
  late BrightonFeedSession session;
  late List<MediaSource> sources;
  final created = <_Player>[];
  _Player Function(String)? create;
  setUp(() {
    created.clear();
    create = null;
    sources = [memorySource(), memorySource(id: 'b')];
    loader = Mp4RangeLoader(transport: MemoryTransport());
    prefetch = FeedPrefetchCoordinator(loader, scene: PlaybackScene.single);
    session = BrightonFeedSession(
      prefetch: prefetch,
      controllerFactory: (source) {
        if (created.any((v) => !v.isDisposed)) {
          throw StateError('Previous player has not released');
        }
        final player =
            create?.call(source.uri.toString()) ??
            _Player(source.uri.toString());
        created.add(player);
        return player;
      },
    );
  });
  tearDown(() async {
    for (final player in created) {
      if (player.initializeGate?.isCompleted == false) {
        player.initializeGate!.complete();
      }
      if (player.releaseGate?.isCompleted == false) {
        player.releaseGate!.complete();
      }
    }
    try {
      await session.close();
    } catch (_) {
      // Release failure is the expected observation in one regression.
    }
    await prefetch.close();
    await loader.close();
  });

  PlaybackChecks checks({
    PlaybackPositionReader? reader,
    bool native = false,
    bool observeFrames = false,
  }) => PlaybackChecks(
    resourceDigests: sources.map((s) => s.key.digest).toList(),
    activate: (index) => session.activate(sources[index]),
    observeOutputFrames: observeFrames,
    readPosition: native
        ? null
        : reader ?? (p) => (p as _Player).queryPosition(),
    pollInterval: const Duration(milliseconds: 1),
    operationTimeout: const Duration(milliseconds: 150),
    releaseTimeout: const Duration(milliseconds: 150),
  );

  test(
    'five checks per source use fresh reopen and retain every planned check',
    () async {
      final run = checks();
      await run.run();
      final report = run.snapshot();
      expect(report['planned'], 10);
      expect(report['passed'], 10);
      expect(report['notRun'], 0);
      expect(report['allChecksPassed'], isTrue);
      expect(report['releaseStatus'], 'released');
      expect(report['visibleFrameEvidence'], 'unavailable');
      expect(report['positionEvidence'], 'injected_position_reader');
      expect(created, hasLength(4));
      expect(created.every((v) => v.isDisposed), isTrue);
      final records = report['records']! as List;
      expect(
        records
            .where((r) => r['case'] == 'seek25')
            .every((r) => r['positionErrorMs'] == 0),
        isTrue,
      );
    },
  );

  test(
    'optimistic seek state cannot substitute for a backend position query',
    () async {
      sources = [sources.first];
      create = (url) => _Player(url)..misreportPausedSeeks = true;
      final run = checks();
      await run.run();
      final report = run.snapshot();
      expect(report['passed'], 2);
      expect(report['timedOut'], 1);
      expect(report['notRun'], 2);
      expect(report['allChecksPassed'], isFalse);
      expect(report['cancelReason'], 'operation_timeout');
      expect(created.single.position, const Duration(milliseconds: 2500));
      expect((report['records']! as List).last['case'], 'seek25');
    },
  );

  test(
    'cancelling a pending native read releases and ignores a late error',
    () async {
      final gate = Completer<Duration?>();
      final entered = Completer<void>();
      final run = checks(
        reader: (_) {
          if (!entered.isCompleted) entered.complete();
          return gate.future;
        },
      );
      final done = run.run();
      await entered.future;
      run.cancel('background');
      await done;
      gate.completeError(StateError('https://private.example/?token=secret'));
      await Future<void>.delayed(Duration.zero);
      final report = run.snapshot();
      expect(report['cancelled'], 1);
      expect(report['notRun'], 9);
      expect(report['releaseStatus'], 'released');
      expect(report['cancelReason'], 'background');
      expect(created, hasLength(1));
      expect(created.single.plays, 1);
      expect(jsonEncode(report), isNot(contains('secret')));
    },
  );

  test(
    'pending initialization cancellation waits for actual release before finishing',
    () async {
      final initialized = Completer<void>();
      final release = Completer<void>();
      final made = Completer<void>();
      create = (url) {
        final player = _Player(url)
          ..initializeGate = initialized
          ..releaseGate = release;
        made.complete();
        return player;
      };
      final run = checks();
      var finished = false;
      final done = run.run().then((_) => finished = true);
      await made.future;
      run.cancel();
      await Future<void>.delayed(Duration.zero);
      expect(finished, isFalse);
      expect(run.snapshot()['releaseStatus'], 'pending');
      initialized.complete();
      release.complete();
      await done;
      expect(created.single.plays, 0);
      expect(run.snapshot()['releaseStatus'], 'released');
      expect(run.snapshot()['notRun'], 9);
    },
  );

  test(
    'release failure is sticky and prevents the next source from opening',
    () async {
      create = (url) => _Player(url)..failRelease = true;
      final run = checks();
      await run.run();
      final report = run.snapshot();
      expect(created, hasLength(1));
      expect(report['releaseStatus'], 'failed');
      expect(report['passed'], 4);
      expect(report['failed'], 1);
      expect(report['notRun'], 5);
      expect(report['allChecksPassed'], isFalse);
    },
  );

  test(
    'source failure keeps dependent skips in the denominator and omits secrets',
    () async {
      create = (url) => _Player(url)..failInitialize = created.length == 2;
      final run = checks();
      await run.run();
      final report = run.snapshot();
      expect(report['passed'], 5);
      expect(report['failed'], 1);
      expect(report['skipped'], 4);
      expect(report['notRun'], 0);
      expect(report['allChecksPassed'], isFalse);
      expect(jsonEncode(report), isNot(contains('secret')));
      expect(jsonEncode(report), isNot(contains('https://')));
    },
  );

  test(
    'missing native position capability fails instead of using controller state',
    () async {
      sources = [sources.first];
      final run = checks(native: true);
      await run.run();
      expect(run.snapshot()['passed'], 0);
      expect(run.snapshot()['failed'], 1);
      expect(run.snapshot()['skipped'], 4);
      expect(run.snapshot()['allChecksPassed'], isFalse);
      expect(run.snapshot()['visibleFrameEvidence'], 'unavailable');
    },
  );
  test(
    'final cleanup failure cannot turn five successful checks into a passed run',
    () async {
      sources = [sources.first];
      create = (url) => _Player(url)..failRelease = created.length == 1;
      final run = checks();
      await run.run();
      final report = run.snapshot();
      expect(report['passed'], 5);
      expect(report['releaseStatus'], 'failed');
      expect(report['allChecksPassed'], isFalse);
      expect(report['runOutcome'], 'failed');
    },
  );

  test('advancing positions cannot hide a concurrent playback error', () async {
    sources = [sources.first];
    var reads = 0;
    final run = checks(
      reader: (p) async {
        final player = p as _Player;
        final position = await player.queryPosition();
        if (++reads == 2) player.forceError = true;
        return position;
      },
    );
    await run.run();
    final report = run.snapshot();
    expect(report['passed'], 0);
    expect(report['failed'], 1);
    expect(report['allChecksPassed'], isFalse);
    expect((report['records']! as List).first['reason'], 'playback_failed');
  });

  test(
    'optional frame observations remain distinct from position results',
    () async {
      create = (url) => _FramePlayer(
        url,
        sources.firstWhere((s) => s.uri.toString() == url).key.digest,
      );
      final run = checks(observeFrames: true);
      await run.run();
      final report = run.snapshot();
      expect(report['passed'], 10);
      expect(report['visibleFrameEvidence'], 'unavailable');
      for (final record in report['records']! as List) {
        expect(record['frameObservation'], 'texture_buffer_provided');
        expect(record['outputFrame']['visibleFrameEvidence'], 'unavailable');
      }
    },
  );

  test(
    'cancellation interrupts frame observation without waiting for its window',
    () async {
      sources = [sources.first];
      final entered = Completer<void>();
      final run = checks(
        observeFrames: true,
        reader: (player) async {
          final result = await (player as _Player).queryPosition();
          if (!entered.isCompleted) entered.complete();
          return result;
        },
      );
      final done = run.run();
      await entered.future;
      await Future<void>.delayed(const Duration(milliseconds: 5));
      run.cancel();
      await done;
      expect(run.snapshot()['cancelled'], 1);
      expect(run.snapshot()['passed'], 0);
      expect(run.snapshot()['notRun'], 4);
    },
  );

  test(
    'cancelling an outstanding seek prevents its late completion from playing',
    () async {
      sources = [sources.first];
      final gate = Completer<void>();
      final entered = Completer<void>();
      create = (url) => _Player(url)
        ..seekGate = gate
        ..seekEntered = entered;
      final run = checks();
      final done = run.run();
      await entered.future;
      run.cancel();
      await done;
      gate.complete();
      await Future<void>.delayed(Duration.zero);
      expect(created.single.plays, 1);
      expect(created.single.isDisposed, isTrue);
      expect(run.snapshot()['passed'], 1);
      expect(run.snapshot()['cancelled'], 1);
      expect(run.snapshot()['notRun'], 3);
      expect(run.snapshot()['allChecksPassed'], isFalse);
    },
  );
}

class _Player extends BrightonVideoController {
  _Player(String url) : super(sourceUrl: url);
  Completer<void>? initializeGate, releaseGate;
  Completer<void>? seekGate, seekEntered;
  bool failInitialize = false, failRelease = false;
  bool forceError = false;
  bool misreportPausedSeeks = false;
  bool playing = false;
  int plays = 0;
  Duration actual = Duration.zero, optimistic = Duration.zero;
  @override
  Duration get duration => const Duration(seconds: 10);
  @override
  Duration get position => optimistic;
  @override
  bool get isInitialized => true;
  @override
  bool get hasError => forceError;
  @override
  bool get isPlaying => playing;
  @override
  Future<void> initialize() async {
    if (failInitialize) {
      throw StateError('https://private.example/?token=secret');
    }
    await initializeGate?.future;
  }

  @override
  Future<void> play() async {
    playing = true;
    plays++;
  }

  @override
  Future<void> pause() async {
    playing = false;
  }

  @override
  Future<void> seekTo(Duration target) async {
    if (seekEntered?.isCompleted == false) seekEntered!.complete();
    await seekGate?.future;
    optimistic = target;
    actual = target;
  }

  Future<Duration?> queryPosition() async {
    if (playing) actual += const Duration(milliseconds: 200);
    return misreportPausedSeeks && !playing ? Duration.zero : actual;
  }

  @override
  Future<void> close() async {
    await releaseGate?.future;
    if (failRelease) throw StateError('release_failed');
    playing = false;
    await super.close();
  }
}

class _FramePlayer extends _Player {
  _FramePlayer(super.url, this.digest);
  final String digest;
  Duration? target;
  @override
  Future<void> seekTo(Duration position) async {
    await super.seekTo(position);
    target = position;
  }

  @override
  BrightonOutputFrame get lastOutputFrame => BrightonOutputFrame(
    ticket: 1,
    resourceDigest: digest,
    sessionId: 1,
    generation: 1,
    operationId: 1,
    surfaceGeneration: 1,
    pts: target ?? actual,
    target: target,
    nativeUptimeMs: 1,
  );
}
