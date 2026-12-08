import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Audit Phase 1 UI & interaction regressions', () {
    testWidgets(
      'systemBridge does not overwrite OS volume on mount, reads initial brightness, and resets brightness on dispose',
      (tester) async {
        final volumeWrites = <double>[];
        final brightnessWrites = <double>[];
        var brightnessResets = 0;

        final bridge = CallbackBrightonSystemBridge(
          onGetScreenBrightness: () async => 0.25,
          onSetScreenBrightness: (v) async => brightnessWrites.add(v),
          onResetScreenBrightness: () async => brightnessResets++,
          onGetSystemVolume: () async => 0.4,
          onSetSystemVolume: (v) async => volumeWrites.add(v),
        );

        final controller = _StubPlayerController(
          duration: const Duration(seconds: 60),
          position: const Duration(seconds: 10),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 300,
                child: BrightonVideoPlayer(
                  controller: controller,
                  systemBridge: bridge,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // Mounting with default volume=1.0 must never push 100% volume to OS.
        expect(volumeWrites, isEmpty);
        expect(brightnessResets, 0);

        // Drag down slightly on the left side: should start from fetched 0.25
        // rather than jumping down from default 1.0.
        final rect = tester.getRect(find.byType(BrightonVideoPlayer));
        await tester.dragFrom(
          Offset(rect.left + rect.width * 0.25, rect.center.dy),
          const Offset(0, 30),
        );
        await tester.pump();
        expect(brightnessWrites, isNotEmpty);
        expect(brightnessWrites.last, lessThan(0.25));

        // Flush GestureLayer HUD timer cleanly and dispose widget.
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        expect(brightnessResets, 1);
        controller.dispose();
      },
    );

    testWidgets(
      'StreamingProUIDelegate lock button immediately blocks PlayerGestureLayer',
      (tester) async {
        final controller = _StubPlayerController(
          duration: const Duration(seconds: 60),
          position: const Duration(seconds: 20),
        );
        final delegate = StreamingProUIDelegate();

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 640,
                height: 360,
                child: BrightonVideoPlayer(
                  controller: controller,
                  uiDelegate: delegate,
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // Single tap to reveal controls and lock button.
        final rect = tester.getRect(find.byType(BrightonVideoPlayer));
        await tester.tapAt(rect.center);
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump(const Duration(milliseconds: 300));

        // Tap lock icon.
        final lockIcon = find.byIcon(Icons.lock_open_rounded);
        expect(lockIcon, findsOneWidget);
        await tester.tap(lockIcon);
        await tester.pump(const Duration(milliseconds: 350));
        expect(delegate.isLocked, isTrue);

        // Right-zone double tap must be blocked immediately without waiting
        // for any controller notification.
        final rightPoint = Offset(
          rect.left + rect.width * 0.85,
          rect.center.dy,
        );
        await tester.tapAt(rightPoint);
        await tester.pump(const Duration(milliseconds: 50));
        await tester.tapAt(rightPoint);
        await tester.pump(const Duration(milliseconds: 60));
        expect(controller.lastSeekTarget, isNull);

        await tester.pump(const Duration(seconds: 4));
        await tester.pumpWidget(const SizedBox.shrink());
        controller.dispose();
      },
    );

    testWidgets(
      'ModernUIDelegate background does not block interactive overlays while controls are visible',
      (tester) async {
        final controller = _StubPlayerController(
          duration: const Duration(seconds: 60),
          position: const Duration(seconds: 10),
        );
        var overlayTaps = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 400,
                height: 240,
                child: BrightonVideoPlayer(
                  controller: controller,
                  uiDelegate: ModernUIDelegate(),
                  overlays: [
                    Center(
                      child: ElevatedButton(
                        onPressed: () => overlayTaps++,
                        child: const Text('OverlayAction'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // Tap to show ModernUIDelegate controls & background scrim.
        await tester.tapAt(const Offset(20, 20));
        await tester.pump(const Duration(milliseconds: 350));
        await tester.pump(const Duration(milliseconds: 300));

        await tester.tap(find.text('OverlayAction'));
        await tester.pump(const Duration(milliseconds: 350));
        expect(overlayTaps, 1);

        await tester.pump(const Duration(seconds: 4));
        await tester.pumpWidget(const SizedBox.shrink());
        controller.dispose();
      },
    );

    testWidgets(
      'PlayerGestureLayer ignores horizontal drags starting within edgeGuardPx',
      (tester) async {
        final controller = _StubPlayerController(
          duration: const Duration(seconds: 60),
          position: const Duration(seconds: 25),
        );
        var previewStarted = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Center(
              child: SizedBox(
                width: 300,
                height: 200,
                child: PlayerGestureLayer(
                  controller: controller,
                  config: const BrightonGestureConfig(edgeGuardPx: 20),
                  isLocked: false,
                  onTap: () {},
                  onDoubleTap: () {},
                  onSeekPreviewStart: (_) => previewStarted++,
                  onSeekPreviewUpdate: (_) {},
                  onSeekCommit: (_) {},
                  onSeekCancel: () {},
                  child: const ColoredBox(color: Colors.black),
                ),
              ),
            ),
          ),
        );

        final rect = tester.getRect(find.byType(PlayerGestureLayer));
        // Start drag inside left edge guard (dx = 6 < 20).
        await tester.dragFrom(
          Offset(rect.left + 6, rect.center.dy),
          const Offset(80, 0),
        );
        await tester.pump();
        expect(previewStarted, 0);

        // Start drag in middle (dx = 150) -> triggers seek preview.
        await tester.dragFrom(rect.center, const Offset(60, 0));
        await tester.pump(const Duration(milliseconds: 500));
        expect(previewStarted, 1);

        await tester.pumpWidget(const SizedBox.shrink());
        controller.dispose();
      },
    );

    testWidgets(
      'LiquidGlassUIDelegate and StreamingProUIDelegate render title, timestamps, speed, quality, error text, and LIVE badge',
      (tester) async {
        final controller = _StubPlayerController(
          duration: const Duration(seconds: 60),
          position: const Duration(seconds: 10),
        );
        final liquid = LiquidGlassUIDelegate(
          title: 'Big Buck Bunny',
          errorTitle: 'Load failed',
          retryLabel: 'Retry now',
        );
        final pro = StreamingProUIDelegate(
          title: 'Sintel Pro',
          qualityLabel: '1080P',
          errorTitle: 'Stream error',
          retryLabel: 'Reload',
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  SizedBox(
                    width: 640,
                    height: 180,
                    child: Builder(
                      builder: (context) => Stack(
                        children: [
                          liquid.buildTopBar(context, controller, true),
                          liquid.buildBottomBar(
                            context,
                            controller,
                            true,
                            false,
                            Duration.zero,
                            (_) {},
                          ),
                        ],
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 640,
                    height: 180,
                    child: Builder(
                      builder: (context) => Stack(
                        children: [
                          pro.buildTopBar(context, controller, true),
                          pro.buildBottomBar(
                            context,
                            controller,
                            true,
                            false,
                            Duration.zero,
                            (_) {},
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

        expect(find.text('Big Buck Bunny'), findsOneWidget);
        expect(find.text('Sintel Pro'), findsOneWidget);
        expect(find.text('1080P'), findsOneWidget);
        expect(find.text('00:10 / 01:00'), findsNWidgets(2));
        expect(find.text('1.0x'), findsNWidgets(2));

        // Verify error views show errorTitle, errorMsg, and retryLabel.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Column(
                children: [
                  Expanded(
                    child: Builder(
                      builder: (c) =>
                          liquid.buildError(c, 'Network timeout', () {}),
                    ),
                  ),
                  Expanded(
                    child: Builder(
                      builder: (c) => pro.buildError(c, 'HTTP 403', () {}),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
        expect(find.text('Load failed'), findsOneWidget);
        expect(find.text('Network timeout'), findsOneWidget);
        expect(find.text('Retry now'), findsOneWidget);
        expect(find.text('Stream error'), findsOneWidget);
        expect(find.text('HTTP 403'), findsOneWidget);
        expect(find.text('Reload'), findsOneWidget);

        // Verify LIVE badge when controller.isLive is true.
        final liveController = _StubPlayerController(
          duration: Duration.zero,
          position: Duration.zero,
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 640,
                height: 120,
                child: Builder(
                  builder: (c) => pro.buildBottomBar(
                    c,
                    liveController,
                    true,
                    false,
                    Duration.zero,
                    (_) {},
                  ),
                ),
              ),
            ),
          ),
        );
        expect(find.text('LIVE'), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        controller.dispose();
        liveController.dispose();
      },
    );

    testWidgets(
      'isPortraitPlayerLayout treats unfolded foldable widths (>=600) as wide layout',
      (tester) async {
        late bool foldableIsPortrait;
        late bool phoneIsPortrait;

        await tester.pumpWidget(
          MaterialApp(
            home: Column(
              children: [
                Builder(
                  builder: (context) {
                    foldableIsPortrait = isPortraitPlayerLayout(
                      const BoxConstraints.tightFor(width: 720, height: 800),
                      context,
                    );
                    phoneIsPortrait = isPortraitPlayerLayout(
                      const BoxConstraints.tightFor(width: 390, height: 844),
                      context,
                    );
                    return const SizedBox.shrink();
                  },
                ),
              ],
            ),
          ),
        );

        expect(foldableIsPortrait, isFalse);
        expect(phoneIsPortrait, isTrue);
      },
    );
  });
}

class _StubPlayerController extends BrightonVideoController {
  _StubPlayerController({
    required Duration duration,
    required Duration position,
  }) : _fakeDuration = duration,
       _fakePosition = position,
       super(sourceUrl: 'asset:///assets/audit_demo.mp4', autoPlay: true);

  final Duration _fakeDuration;
  Duration _fakePosition;
  Duration? lastSeekTarget;

  @override
  bool get isInitialized => true;

  @override
  bool get isLive => _fakeDuration == Duration.zero;

  @override
  bool get isPlaying => true;

  @override
  bool get isPlayRequested => true;

  @override
  Duration get duration => _fakeDuration;

  @override
  Duration get position => _fakePosition;

  @override
  Future<void> initialize() async {
    notifyListeners();
  }

  @override
  Future<void> seekTo(Duration target) async {
    _fakePosition = target;
    lastSeekTarget = target;
    notifyListeners();
  }
}
