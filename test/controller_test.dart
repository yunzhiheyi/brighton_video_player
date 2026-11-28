import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:brighton_video_player/brighton_video_player.dart';

void main() {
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
