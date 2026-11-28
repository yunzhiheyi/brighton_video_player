import 'dart:async';
import 'dart:typed_data';

import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player_example/feed_demo_page.dart';
import 'package:brighton_video_player_example/main.dart';
import 'package:brighton_video_player_example/video_samples.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../test/engine/memory_transport.dart';

const _samples = [
  VideoSample(
    id: 'a',
    title: 'Home A',
    url: 'https://cdn.example/a.mp4?token=secret',
    etag: '"v1"',
  ),
  VideoSample(
    id: 'b',
    title: 'Home B',
    url: 'https://cdn.example/b.mp4',
    etag: '"v1"',
  ),
  VideoSample(
    id: 'c',
    title: 'Home C',
    url: 'https://cdn.example/c.mp4',
    etag: '"v1"',
  ),
];

Future<void> _pump(WidgetTester tester) async {
  for (var i = 0; i < 4; i++) {
    await tester.pump(const Duration(milliseconds: 50));
    // Service cancellation and engine asset loading may complete in the real
    // event loop. Let them settle between deterministic UI frames.
    await tester.runAsync(() async {
      await Future<void>.delayed(Duration.zero);
    });
  }
  await tester.pump();
}

void main() {
  late Mp4RangeLoader loader;
  late Mp4LoopbackProxy proxy;
  late MemoryTransport transport;
  final created = <_Controller>[];
  final reports = <Map<String, Object?>>[];
  var runtimeReady = false;
  setUp(() {
    created.clear();
    reports.clear();
    runtimeReady = false;
  });
  void ensureRuntime() {
    if (runtimeReady) return;
    runtimeReady = true;
    transport = MemoryTransport();
    loader = Mp4RangeLoader(
      transport: transport,
      cache: _Cache(),
      maxRangeBytes: 4,
    );
    proxy = Mp4LoopbackProxy(loader);
  }

  void demoTest(String name, Future<void> Function(WidgetTester) body) {
    testWidgets(name, (tester) async {
      try {
        await body(tester);
      } finally {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpWidget(const SizedBox());
        await _pump(tester);
        if (runtimeReady) {
          await proxy.close();
          await loader.close();
          runtimeReady = false;
        }
      }
    });
  }

  _Controller factory(VideoSample sample, BrightonPlaybackStrategy strategy) {
    if (created.any((controller) => !controller.isDisposed)) {
      throw StateError('A previous controller is still active');
    }
    final controller = _Controller(sample.url, strategy);
    created.add(controller);
    return controller;
  }

  FeedDemoPage page({
    FeedDemoRoute route = FeedDemoRoute.direct,
    Duration releaseTimeout = const Duration(seconds: 15),
    BrightonVideoController Function(VideoSample, BrightonPlaybackStrategy)?
    create,
    Future<Duration?> Function(BrightonVideoController)? positionReader,
  }) {
    ensureRuntime();
    return FeedDemoPage(
      samples: _samples,
      loader: loader,
      proxy: proxy,
      initialRoute: route,
      controllerFactory: create ?? factory,
      onReport: reports.add,
      releaseTimeout: releaseTimeout,
      checkPositionReader: positionReader,
    );
  }

  Future<Map<String, Object?>> export(WidgetTester tester) async {
    await tester.tap(find.text('Copy report'));
    await tester.pump();
    return reports.last;
  }

  demoTest('in-app checks release the manual player and export all checks', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: page(
          positionReader: (p) async {
            final player = p as _Controller;
            if (player._playing) {
              player._position += const Duration(milliseconds: 200);
            }
            return player._position;
          },
        ),
      ),
    );
    await _pump(tester);
    await tester.tap(find.text('Run checks'));
    for (var i = 0; i < 30; i++) {
      await _pump(tester);
      if (find.text('Stop checks').evaluate().isEmpty) break;
    }
    expect(find.text('Run checks'), findsOneWidget);
    expect(created, hasLength(7));
    expect(created.every((p) => p.isDisposed), isTrue);
    final data = await export(tester);
    final current = data['current']! as Map;
    final checks = current['deviceChecks']! as Map;
    expect(checks['planned'], 15);
    expect(checks['passed'], 15);
    expect(checks['allChecksPassed'], isTrue);
    expect(checks['visibleFrameEvidence'], 'unavailable');
    expect(data['previousRuns'], hasLength(1));
    expect(tester.takeException(), isNull);
  });

  demoTest(
    'background cancels checks and a late native query cannot restart playback',
    (tester) async {
      final gate = Completer<Duration?>();
      var queried = false;
      await tester.pumpWidget(
        MaterialApp(
          home: page(
            positionReader: (_) {
              queried = true;
              return gate.future;
            },
          ),
        ),
      );
      await _pump(tester);
      await tester.tap(find.text('Run checks'));
      await _pump(tester);
      expect(queried, isTrue);
      expect(find.text('Stop checks'), findsOneWidget);
      expect(find.byType(BrightonVideoPlayer), findsOneWidget);
      final count = created.length;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _pump(tester);
      gate.complete(const Duration(seconds: 99));
      await _pump(tester);
      expect(created, hasLength(count));
      expect(created.every((p) => p.isDisposed), isTrue);
      final checks =
          ((await export(tester))['current']! as Map)['deviceChecks']! as Map;
      expect(checks['cancelReason'], 'background');
      expect(checks['cancelled'], 1);
      expect(checks['notRun'], 14);
      expect(checks['allChecksPassed'], isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  demoTest(
    'rapid navigation, reopen and replay preserve one current controller',
    (tester) async {
      await tester.pumpWidget(MaterialApp(home: page()));
      await _pump(tester);
      expect(created, hasLength(1));
      await tester.tap(find.text('Next'));
      await tester.tap(find.text('Next'));
      await _pump(tester);
      expect(created.last.sourceUrl, _samples[2].url);
      final beforeReplay = created.length;
      await tester.tap(find.text('Replay'));
      await _pump(tester);
      expect(created, hasLength(beforeReplay));
      expect(created.last.seeks.last, Duration.zero);
      await tester.tap(find.text('Seek 25%'));
      await _pump(tester);
      expect(created.last.seeks.last, const Duration(seconds: 25));
      await tester.tap(find.text('Reopen'));
      await _pump(tester);
      expect(created, hasLength(beforeReplay + 1));
      expect(created[created.length - 2].isDisposed, isTrue);
      final data = await export(tester);
      final counts = (data['current']! as Map)['activations'] as Map;
      expect(counts['requested'], 4);
      expect(counts['pending'], 0);
      expect(
        transport.ranges,
        isEmpty,
      ); // Direct comparison must not preload another engine.
      await tester.pumpWidget(const SizedBox());
      await _pump(tester);
      expect(created.every((controller) => controller.isDisposed), isTrue);
    },
  );
  demoTest(
    'route comparison archives distinct runs and uses L2 only for Range',
    (tester) async {
      await tester.pumpWidget(MaterialApp(home: page()));
      await _pump(tester);
      await tester.tap(find.byType(DropdownButtonFormField<FeedDemoRoute>));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.tap(find.text('Range proxy').last);
      await _pump(tester);
      final data = await export(tester);
      final old = (data['previousRuns']! as List).single as Map;
      final current = data['current']! as Map;
      expect(old['requestedRoute'], 'direct');
      expect(current['requestedRoute'], 'rangeProxy');
      expect((old['prefetch'] as Map)['observedBodyBytes'], 0);
      expect((current['prefetch'] as Map)['observedBodyBytes'], 4);
      expect(
        (current['prefetch'] as Map)['consumedCacheBytes'],
        0,
      ); // Injected player has consumed no media.
      expect(current['visibleFrameEvidence'], 'unavailable');
      expect(current.toString(), isNot(contains('token=secret')));
      await tester.pumpWidget(const SizedBox());
      await _pump(tester);
    },
  );
  demoTest(
    'phone layout retains a usable video viewport and visible report controls',
    (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(MaterialApp(home: page()));
      await _pump(tester);
      expect(tester.getSize(find.byType(PageView)).height, greaterThan(80));
      expect(find.text('Copy report'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await _pump(tester);
    },
  );
  demoTest(
    'vertical swipes change source and reverse direction without another active player',
    (tester) async {
      await tester.pumpWidget(MaterialApp(home: page()));
      await _pump(tester);
      final height = tester.getSize(find.byType(PageView)).height;
      await tester.drag(find.byType(PageView), Offset(0, -height * 0.8));
      await tester.pump(const Duration(milliseconds: 400));
      await _pump(tester);
      expect(created.last.sourceUrl, _samples[1].url);
      await tester.drag(find.byType(PageView), Offset(0, height * 0.8));
      await tester.pump(const Duration(milliseconds: 400));
      await _pump(tester);
      expect(created.last.sourceUrl, _samples[0].url);
      expect(created, hasLength(3));
      await tester.pumpWidget(const SizedBox());
      await _pump(tester);
    },
  );
  demoTest(
    'background pauses playback and foreground restores only the prior playing intent',
    (tester) async {
      await tester.pumpWidget(MaterialApp(home: page()));
      await _pump(tester);
      final controller = created.single;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      expect(controller.isPlaying, isFalse);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _pump(tester);
      expect(controller.isPlaying, isTrue);
      await controller.pause();
      final plays = controller.plays;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _pump(tester);
      expect(controller.plays, plays);
      await tester.pumpWidget(const SizedBox());
      await _pump(tester);
    },
  );
  demoTest(
    'pending preparation is cancelled in the background and never plays late',
    (tester) async {
      final gate = Completer<void>();
      await tester.pumpWidget(
        MaterialApp(
          home: page(
            create: (sample, strategy) {
              final controller = factory(sample, strategy);
              if (created.length == 1) controller.initializeGate = gate;
              return controller;
            },
          ),
        ),
      );
      await _pump(tester);
      final old = created.single;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      gate.complete();
      expect(old.plays, 0);
      expect(old.isDisposed, isTrue);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _pump(tester);
      expect(created, hasLength(2));
      expect(created.last.isPlaying, isTrue);
      expect(old.plays, 0);
      final data = await export(tester);
      expect(((data['current'] as Map)['activations'] as Map)['cancelled'], 1);
      await tester.pumpWidget(const SizedBox());
      await _pump(tester);
    },
  );
  demoTest('startup errors appear as failed attempts in the exported report', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: page(
          create: (sample, strategy) =>
              factory(sample, strategy)..failInitialize = true,
        ),
      ),
    );
    await _pump(tester);
    expect(
      find.text('Video could not start. Check the sample and connection.'),
      findsOneWidget,
    );
    final data = await export(tester);
    final counts = (data['current']! as Map)['activations'] as Map;
    expect(counts['failed'], 1);
    expect(counts['ready'], 0);
    expect(counts['pending'], 0);
    await tester.pumpWidget(const SizedBox());
    await _pump(tester);
  });
  demoTest(
    'release timeout is reported and prevents another player from starting',
    (tester) async {
      final gate = Completer<void>();
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: page(releaseTimeout: const Duration(milliseconds: 20)),
          ),
        );
        await _pump(tester);
        created.single.releaseGate = gate;
        await tester.tap(find.byType(DropdownButtonFormField<FeedDemoRoute>));
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.text('Range proxy').last);
        await _pump(tester);
        expect(created, hasLength(1));
        expect(
          find.text(
            'Player release failed. Restart the demo before playing another video.',
          ),
          findsOneWidget,
        );
        final data = await export(tester);
        expect((data['current'] as Map)['releaseStatus'], 'failed');
        expect(
          ((data['previousRuns'] as List).single as Map)['releaseStatus'],
          'failed',
        );
      } finally {
        if (!gate.isCompleted) gate.complete();
        await tester.pumpWidget(const SizedBox());
        await _pump(tester);
      }
    },
  );
  demoTest(
    'leaving Feed after release failure does not create a replacement single player',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: DemoPage(samples: _samples, controllerFactory: factory),
        ),
      );
      await _pump(tester);
      await tester.scrollUntilVisible(find.text('Feed demo'), 200);
      await tester.tap(find.text('Feed demo'));
      await _pump(tester);
      await tester.pump(const Duration(milliseconds: 400));
      await _pump(tester);
      expect(created, hasLength(2));
      created.last.failRelease = true;
      await tester.tap(find.byKey(const ValueKey('feed-back')));
      await _pump(tester);
      await tester.pump(const Duration(milliseconds: 400));
      await _pump(tester);
      expect(created, hasLength(2));
      expect(
        find.text(
          'Playback stopped because release did not complete. Restart the demo.',
        ),
        findsOneWidget,
      );
      await tester.pumpWidget(const SizedBox());
      await _pump(tester);
    },
  );
  demoTest(
    'opening and leaving Feed releases players before restoring the single demo',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: DemoPage(samples: _samples, controllerFactory: factory),
        ),
      );
      await _pump(tester);
      await tester.scrollUntilVisible(find.text('Feed demo'), 200);
      await tester.tap(find.text('Feed demo'));
      await _pump(tester);
      await tester.pump(const Duration(milliseconds: 400));
      await _pump(tester);
      expect(find.byType(FeedDemoPage), findsOneWidget);
      expect(created.first.isDisposed, isTrue);
      expect(created, hasLength(2));
      await tester.tap(find.byKey(const ValueKey('feed-back')));
      await _pump(tester);
      await tester.pump(const Duration(milliseconds: 400));
      await _pump(tester);
      expect(find.byType(FeedDemoPage), findsNothing);
      expect(created, hasLength(3));
      expect(created[1].isDisposed, isTrue);
      expect(created.last.sourceUrl, _samples.first.url);
      await tester.pumpWidget(const SizedBox());
      await _pump(tester);
    },
  );
}

class _Controller extends BrightonVideoController {
  _Controller(String url, BrightonPlaybackStrategy strategy)
    : super(sourceUrl: url, playbackStrategy: strategy);
  Completer<void>? initializeGate;
  Completer<void>? releaseGate;
  bool failRelease = false;
  bool failInitialize = false, _playing = false;
  int plays = 0;
  final seeks = <Duration>[];
  Duration _position = Duration.zero;
  @override
  bool get isInitialized => true;
  @override
  bool get isPlaying => _playing;
  @override
  Duration get position => _position;
  @override
  Duration get duration => const Duration(seconds: 100);
  @override
  Future<void> initialize() async {
    if (failInitialize) throw StateError('sample failed');
    await initializeGate?.future;
  }

  @override
  Future<void> play() async {
    plays++;
    _playing = true;
    notifyListeners();
  }

  @override
  Future<void> pause() async {
    _playing = false;
    notifyListeners();
  }

  @override
  Future<void> seekTo(Duration target) async {
    seeks.add(target);
    _position = target;
    notifyListeners();
  }

  @override
  Future<void> close() async {
    dispose();
    await releaseGate?.future;
    if (failRelease) throw StateError('Release failed');
  }
}

class _Cache implements SpanCache {
  final _data = <String, CachedRange>{};
  @override
  Future<CachedRange?> read(MediaSource source, ByteRange range) async =>
      _data[source.key.digest];
  @override
  Future<void> commit(
    MediaSource source,
    RangeResponseInfo info,
    Uint8List bytes,
  ) async {
    _data[source.key.digest] = CachedRange(
      info: info,
      bytes: Uint8List.fromList(bytes),
    );
  }

  @override
  Future<void> invalidate(ResourceKey key) async {
    _data.remove(key.digest);
  }
}
