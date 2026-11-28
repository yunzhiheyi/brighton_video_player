import 'package:flutter_test/flutter_test.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';

void main() {
  testWidgets('example wiring can render player widget', (
    WidgetTester tester,
  ) async {
    final controller = _FakeExampleController();

    await tester.pumpWidget(
      MaterialApp(home: BrightonVideoPlayer(controller: controller)),
    );
    await tester.pump();

    expect(find.byType(BrightonVideoPlayer), findsOneWidget);
    expect(controller.initializeCalls, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
  });
}

class _FakeExampleController extends BrightonVideoController {
  _FakeExampleController()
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

class _FakeCacheAdapter implements VideoCacheAdapter {
  @override
  Future<void> downloadInBackground(
    String original, {
    Map<String, String>? headers,
  }) async {}

  @override
  Future<void> init() async {}

  @override
  Future<bool> isCached(
    String original, {
    Map<String, String>? headers,
    bool checkFull = false,
  }) async {
    return false;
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
