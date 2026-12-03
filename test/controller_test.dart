import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:brighton_video_player/brighton_video_player.dart';

void main() {
  testWidgets('double tap pauses requested playback while buffering', (
    tester,
  ) async {
    final controller = _IntentWidgetController();
    await tester.pumpWidget(
      MaterialApp(
        home: BrightonVideoPlayer(
          controller: controller,
          uiDelegate: _NoopUiDelegate(),
        ),
      ),
    );
    await tester.tap(find.byType(BrightonVideoPlayer));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(find.byType(BrightonVideoPlayer));
    await tester.pump(const Duration(milliseconds: 100));
    expect(controller.pauses, 1);
    expect(controller.plays, 0);
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });

  testWidgets('paused buffering shows the resume control instead of loading', (
    tester,
  ) async {
    final controller = _IntentWidgetController(requested: false);
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => ModernUIDelegate().buildCenterControl(
            context,
            controller,
            true,
            false,
            () {},
          ),
        ),
      ),
    );
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.byIcon(Icons.play_arrow), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });

  testWidgets('double tap replays completed requested playback', (
    tester,
  ) async {
    final controller = _IntentWidgetController(completed: true);
    await tester.pumpWidget(
      MaterialApp(
        home: BrightonVideoPlayer(
          controller: controller,
          uiDelegate: _NoopUiDelegate(),
        ),
      ),
    );
    await tester.tap(find.byType(BrightonVideoPlayer));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(find.byType(BrightonVideoPlayer));
    await tester.pump(const Duration(milliseconds: 100));
    expect(controller.plays, 1);
    expect(controller.pauses, 0);
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });

  testWidgets('bottom controls play, auto-hide, and pause while buffering', (
    tester,
  ) async {
    final controller = _IntentWidgetController(
      requested: false,
      buffering: false,
    );
    final player = find.byType(BrightonVideoPlayer);
    final play = find.widgetWithIcon(IconButton, Icons.play_arrow);
    final pause = find.widgetWithIcon(IconButton, Icons.pause);
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SizedBox(
            width: 360,
            height: 203,
            child: BrightonVideoPlayer(controller: controller),
          ),
        ),
      ),
    );

    Future<void> showControls() async {
      await tester.tapAt(tester.getCenter(player) + const Offset(90, 0));
      await tester.pump(const Duration(milliseconds: 350));
      await _pumpControls(tester);
    }

    await showControls();
    await tester.tap(play);
    await _pumpControls(tester);
    expect(controller.plays, 1);
    expect(pause.hitTestable(), findsOneWidget);

    await tester.pump(const Duration(seconds: 3));
    await _pumpControls(tester);
    expect(pause.hitTestable(), findsNothing);

    await showControls();
    controller.buffering = true;
    controller.notifyListeners();
    await tester.pump();
    await tester.tap(pause);
    await _pumpControls(tester);
    expect(controller.pauses, 1);
    expect(play.hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });

  testWidgets('fullscreen controls adapt to orientation and safe edges', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewPadding);
    final controller = _FakeWidgetController();
    await tester.pumpWidget(
      MaterialApp(home: BrightonVideoPlayer(controller: controller)),
    );

    final back = find.byType(BackButtonIcon);
    final play = find.widgetWithIcon(IconButton, Icons.play_arrow);
    final enter = find.widgetWithIcon(IconButton, Icons.fullscreen);
    final exit = find.widgetWithIcon(IconButton, Icons.fullscreen_exit);

    Future<void> showControls() async {
      final surface = find.byWidgetPredicate(
        (widget) => widget is GestureDetector && widget.onDoubleTap != null,
      );
      tester.widget<GestureDetector>(surface).onTap!();
      await _pumpControls(tester);
    }

    await showControls();
    expect(back, findsNothing);
    expect(tester.widget<IconButton>(enter).iconSize, 18);
    expect(tester.getCenter(enter).dy, 844 - 30);
    await tester.tap(enter);
    await _pumpControls(tester);
    expect(controller.isFullscreen, isTrue);
    await showControls();
    expect(back, findsNothing);
    expect(enter, findsNothing);
    expect(tester.widget<IconButton>(exit).iconSize, 22);

    tester.view.physicalSize = const Size(844, 390);
    tester.view.viewPadding = const FakeViewPadding(left: 60, right: 70);
    await _pumpControls(tester);
    expect(back.hitTestable(), findsOneWidget);
    expect(tester.getRect(play).left, 62);
    expect(tester.getCenter(back).dx, tester.getCenter(play).dx);
    expect(tester.getCenter(exit).dy, 390 - 30);
    expect(tester.getRect(exit).right, 844 - 70 - 2);
    await tester.tap(back);
    await _pumpControls(tester);
    expect(controller.isFullscreen, isFalse);
    expect(back, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });

  group('BrightonVideoController cache download', () {
    test('skips background download when full cache already exists', () async {
      final adapter = _FakeCacheAdapter(partialCached: true, fullCached: true);
      final controller = BrightonVideoController(
        sourceUrl: 'https://example.com/video.mp4',
        cacheAdapter: adapter,
      );

      await controller.downloadInBackground();

      expect(adapter.downloadInBackgroundCalls, 0);
      expect(controller.cacheState, BrightonVideoCacheState.fullCached);
      controller.dispose();
    });

    test(
      'continues background download when only partial cache exists',
      () async {
        final adapter = _FakeCacheAdapter(
          partialCached: true,
          fullCached: false,
        );
        final controller = BrightonVideoController(
          sourceUrl: 'https://example.com/video.mp4',
          cacheAdapter: adapter,
        );

        await controller.downloadInBackground();

        expect(adapter.downloadInBackgroundCalls, 1);
        expect(controller.cacheState, BrightonVideoCacheState.partialCached);
        controller.dispose();
      },
    );
  });

  testWidgets('player re-initializes when controller instance changes', (
    tester,
  ) async {
    final first = _FakeWidgetController();
    final second = _FakeWidgetController();

    await tester.pumpWidget(
      MaterialApp(home: BrightonVideoPlayer(controller: first)),
    );
    await tester.pump();
    expect(first.initializeCalls, 1);
    expect(second.initializeCalls, 0);

    await tester.pumpWidget(
      MaterialApp(home: BrightonVideoPlayer(controller: second)),
    );
    await tester.pump();
    expect(first.initializeCalls, 1);
    expect(second.initializeCalls, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    first.dispose();
    second.dispose();
  });

  testWidgets(
    'fullscreen exits through the navigator and clears controller state',
    (tester) async {
      final controller = _FakeWidgetController();
      await tester.pumpWidget(
        MaterialApp(home: BrightonVideoPlayer(controller: controller)),
      );
      await tester.pump();
      controller.enterFullscreen();
      await tester.pump();
      await tester.pump();
      expect(controller.isFullscreen, isTrue);
      tester.state<NavigatorState>(find.byType(Navigator).first).pop();
      await tester.pump();
      await tester.pump();
      expect(controller.isFullscreen, isFalse);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
    },
  );

  testWidgets('default player preserves host orientation through fullscreen', (
    tester,
  ) async {
    final requested = <Object?>[];
    final modes = <Object?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'SystemChrome.setPreferredOrientations') {
          requested.add(call.arguments);
        }
        if (call.method == 'SystemChrome.setEnabledSystemUIMode') {
          modes.add(call.arguments);
        }
        return null;
      },
    );
    final controller = _FakeWidgetController();
    await tester.pumpWidget(
      MaterialApp(
        home: BrightonVideoPlayer(controller: controller, autoRotate: true),
      ),
    );
    controller.enterFullscreen();
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    controller.exitFullscreen();
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    // Disposing while fullscreen must restore system UI even when the player
    // has never taken ownership of the host's orientation lock.
    controller.enterFullscreen();
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    await tester.pumpWidget(const SizedBox());
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    expect(requested, isEmpty);
    expect(modes.last.toString(), contains('SystemUiMode.edgeToEdge'));
    controller.dispose();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );
  });

  testWidgets('portrait fullscreen and exit never request landscape', (
    tester,
  ) async {
    final requested = <List<Object?>>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'SystemChrome.setPreferredOrientations') {
          requested.add(List<Object?>.of(call.arguments as List));
        }
        return null;
      },
    );
    final controller = _FakeWidgetController();
    await tester.pumpWidget(
      MaterialApp(
        home: BrightonVideoPlayer(
          controller: controller,
          fullscreenOrientations: const [DeviceOrientation.portraitUp],
          restoreOrientations: const [DeviceOrientation.portraitUp],
        ),
      ),
    );
    controller.enterFullscreen();
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    controller.exitFullscreen();
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    expect(requested, isNotEmpty);
    expect(
      requested.every(
        (v) => v.length == 1 && v.single == 'DeviceOrientation.portraitUp',
      ),
      isTrue,
    );
    await tester.pumpWidget(const SizedBox());
    controller.dispose();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    );
  });

  for (final exitThroughNavigator in [false, true]) {
    testWidgets(
      'inline output remains active after fullscreen exit: navigator=$exitThroughNavigator',
      (tester) async {
        final controller = _FakeWidgetController();
        await tester.pumpWidget(
          MaterialApp(home: BrightonVideoPlayer(controller: controller)),
        );
        await tester.pump();
        expect(controller.outputAttached, true);
        controller.enterFullscreen();
        for (var i = 0; i < 5; i++) {
          await tester.pump();
        }
        expect(controller.outputAttached, true);
        if (exitThroughNavigator) {
          tester.state<NavigatorState>(find.byType(Navigator).first).pop();
        } else {
          controller.exitFullscreen();
        }
        for (var i = 0; i < 6; i++) {
          await tester.pump();
        }
        expect(controller.isFullscreen, false);
        expect(
          controller.outputAttached,
          true,
          reason:
              'Disposing the old fullscreen surface must not detach the new inline output',
        );
        await tester.pumpWidget(const SizedBox());
        expect(controller.outputAttached, false);
        controller.dispose();
      },
    );
  }

  testWidgets('swapping controllers while fullscreen clears the old session', (
    tester,
  ) async {
    final first = _FakeWidgetController();
    final second = _FakeWidgetController();
    await tester.pumpWidget(
      MaterialApp(home: BrightonVideoPlayer(controller: first)),
    );
    await tester.pump();
    first.enterFullscreen();
    await tester.pump();
    await tester.pump();
    await tester.pumpWidget(
      MaterialApp(home: BrightonVideoPlayer(controller: second)),
    );
    await tester.pump();
    await tester.pump();
    expect(first.isFullscreen, isFalse);
    expect(second.isFullscreen, isFalse);
    expect(second.initializeCalls, 1);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    first.dispose();
    second.dispose();
  });

  test('legacy aliases remain available', () {
    final controller = BrightonVideoController(
      sourceUrl: 'https://example.com/video.mp4',
      cacheAdapter: _FakeCacheAdapter(),
    );
    final JVideoController legacyController = controller;
    final BrightonVideoUiDelegate delegate = _NoopUiDelegate();

    expect(legacyController, same(controller));
    expect(delegate, isA<JVideoUIDelegate>());
    controller.dispose();
  });
}

Future<void> _pumpControls(WidgetTester tester) async {
  for (var frame = 0; frame < 5; frame++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

class _FakeCacheAdapter implements VideoCacheAdapter {
  _FakeCacheAdapter({this.partialCached = false, this.fullCached = false});

  final bool partialCached;
  final bool fullCached;
  int downloadInBackgroundCalls = 0;

  @override
  Future<void> downloadInBackground(
    String original, {
    Map<String, String>? headers,
  }) async {
    downloadInBackgroundCalls += 1;
  }

  @override
  Future<void> init() async {}

  @override
  Future<bool> isCached(
    String original, {
    Map<String, String>? headers,
    bool checkFull = false,
  }) async {
    return checkFull ? fullCached : partialCached;
  }

  @override
  Future<void> preCache(
    String original, {
    Map<String, String>? headers,
    bool downloadNow = true,
  }) async {}

  @override
  Future<void> removeCache(String original, {bool singleFile = false}) async {}

  @override
  Future<Uri> resolvePlayableUri(
    String original, {
    Map<String, String>? headers,
    bool? preferProxy,
  }) async {
    return Uri.parse(original);
  }
}

class _FakeWidgetController extends BrightonVideoController {
  bool outputAttached = false;
  @override
  void setFrameOutputActive(bool active) {
    outputAttached = active;
    super.setFrameOutputActive(active);
  }

  _FakeWidgetController()
    : super(
        sourceUrl: 'https://example.com/video.mp4',
        cacheAdapter: _FakeCacheAdapter(),
      );

  int initializeCalls = 0;

  @override
  Future<void> initialize() async {
    initializeCalls += 1;
    notifyListeners();
  }
}

class _IntentWidgetController extends _FakeWidgetController {
  _IntentWidgetController({
    this.requested = true,
    this.completed = false,
    this.buffering = true,
  });
  bool requested;
  final bool completed;
  bool buffering;
  int plays = 0, pauses = 0;
  @override
  bool get isInitialized => true;
  @override
  bool get isBuffering => !completed && buffering;
  @override
  bool get isPlaying => requested && !isBuffering && !completed;
  @override
  bool get isPlayRequested => requested;
  @override
  bool get isCompleted => completed;
  @override
  Future<void> play() async {
    plays++;
    requested = true;
    notifyListeners();
  }

  @override
  Future<void> pause() async {
    pauses++;
    requested = false;
    notifyListeners();
  }
}

class _NoopUiDelegate extends BrightonVideoUiDelegate {
  @override
  Widget buildBackground(BuildContext context, bool showControls) {
    return const SizedBox.shrink();
  }

  @override
  Widget buildBottomBar(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
    bool isScrubbing,
    Duration displayPosition,
    ValueChanged<Duration> onSeek,
  ) {
    return const SizedBox.shrink();
  }

  @override
  Widget buildCenterControl(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
    bool isScrubbing,
    VoidCallback restartControls,
  ) {
    return const SizedBox.shrink();
  }

  @override
  Widget buildError(
    BuildContext context,
    String errorMsg,
    VoidCallback onRetry,
  ) {
    return const SizedBox.shrink();
  }

  @override
  Widget buildLoading(BuildContext context) {
    return const SizedBox.shrink();
  }

  @override
  Widget buildPoster(BuildContext context, String? posterUrl, BoxFit fit) {
    return const SizedBox.shrink();
  }

  @override
  Widget buildTopBar(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
  ) {
    return const SizedBox.shrink();
  }
}
