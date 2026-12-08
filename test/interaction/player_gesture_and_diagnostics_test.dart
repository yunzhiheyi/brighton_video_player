import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('PlayerGestureLayer', () {
    testWidgets('handles 3-zone double tap and respects lock state', (
      tester,
    ) async {
      final controller = _GestureStubController(
        duration: const Duration(seconds: 60),
        position: const Duration(seconds: 25),
      );
      var centerDoubleTaps = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 300,
              height: 200,
              child: PlayerGestureLayer(
                controller: controller,
                config: const BrightonGestureConfig(
                  doubleTapSeekStep: Duration(seconds: 10),
                ),
                isLocked: false,
                onTap: () {},
                onDoubleTap: () => centerDoubleTaps++,
                onSeekPreviewStart: (_) {},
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

      // Right zone double-tap -> +10s
      final rightPoint = Offset(rect.left + rect.width * 0.85, rect.center.dy);
      await tester.tapAt(rightPoint);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(rightPoint);
      await tester.pump(const Duration(milliseconds: 60));
      expect(controller.lastSeekTarget, const Duration(seconds: 35));

      // Left zone double-tap -> -10s
      final leftPoint = Offset(rect.left + rect.width * 0.15, rect.center.dy);
      await tester.tapAt(leftPoint);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(leftPoint);
      await tester.pump(const Duration(milliseconds: 60));
      expect(controller.lastSeekTarget, const Duration(seconds: 25));

      // Center zone double-tap -> play/pause callback
      await tester.tapAt(rect.center);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(rect.center);
      await tester.pump(const Duration(milliseconds: 60));
      expect(centerDoubleTaps, 1);

      // Flush ripple timer cleanly before unmount.
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    });

    testWidgets('suppresses double-tap seek when controls are locked', (
      tester,
    ) async {
      final controller = _GestureStubController(
        duration: const Duration(seconds: 60),
        position: const Duration(seconds: 25),
      );
      var centerDoubleTaps = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 300,
              height: 200,
              child: PlayerGestureLayer(
                controller: controller,
                config: const BrightonGestureConfig(),
                isLocked: true,
                onTap: () {},
                onDoubleTap: () => centerDoubleTaps++,
                onSeekPreviewStart: (_) {},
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
      await tester.tapAt(rect.center);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(rect.center);
      await tester.pump(const Duration(milliseconds: 60));

      expect(centerDoubleTaps, 0);
      expect(controller.lastSeekTarget, isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
    });
  });

  group('BrightonDiagnosticsOverlay', () {
    testWidgets(
      'renders PENDING before route resolution, shows resolved DIRECT/PROXY, and hides when invisible',
      (tester) async {
        final pendingController = _GestureStubController(
          duration: const Duration(seconds: 60),
          position: const Duration(seconds: 10),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonDiagnosticsOverlay(
                controller: pendingController,
                visible: true,
                l2WarmSlotCount: 3,
                l1PrefetchedCount: 4,
                isMemoryDegraded: true,
              ),
            ),
          ),
        );

        expect(find.textContaining('PENDING'), findsOneWidget);
        expect(find.textContaining('DIRECT'), findsNothing);
        expect(find.textContaining('TTFF'), findsOneWidget);
        expect(find.textContaining('L2 3 slots'), findsOneWidget);
        expect(find.textContaining('MEM_TRIM'), findsOneWidget);

        // Selected PROXY route during initialization (before resolvedPlaybackUri)
        // must display PROXY rather than misreporting DIRECT.
        final pendingProxyController = _GestureStubController(
          duration: const Duration(seconds: 60),
          position: Duration.zero,
          fakeMetrics: const BrightonPlaybackMetrics(
            route: BrightonPlaybackRoute.proxy,
          ),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonDiagnosticsOverlay(
                controller: pendingProxyController,
                visible: true,
              ),
            ),
          ),
        );
        expect(find.textContaining('PROXY'), findsOneWidget);
        expect(find.textContaining('DIRECT'), findsNothing);

        // Resolved DIRECT route displays DIRECT.
        final directController = _GestureStubController(
          duration: const Duration(seconds: 60),
          position: const Duration(seconds: 10),
          fakeResolvedUri: Uri(
            scheme: 'https',
            host: 'example.com',
            path: '/demo.mp4',
          ),
          fakeIsUsingLocalProxy: false,
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonDiagnosticsOverlay(
                controller: directController,
                visible: true,
              ),
            ),
          ),
        );
        expect(find.textContaining('DIRECT'), findsOneWidget);

        // Resolved PROXY route displays PROXY.
        final proxyController = _GestureStubController(
          duration: const Duration(seconds: 60),
          position: const Duration(seconds: 10),
          fakeResolvedUri: Uri(
            scheme: 'http',
            host: '127.0.0.1',
            port: 8080,
            path: '/p/media.mp4',
          ),
          fakeIsUsingLocalProxy: true,
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonDiagnosticsOverlay(
                controller: proxyController,
                visible: true,
              ),
            ),
          ),
        );
        expect(find.textContaining('PROXY'), findsOneWidget);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonDiagnosticsOverlay(
                controller: proxyController,
                visible: false,
              ),
            ),
          ),
        );
        expect(find.textContaining('PROXY'), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        pendingController.dispose();
        pendingProxyController.dispose();
        directController.dispose();
        proxyController.dispose();
      },
    );
  });
}

class _GestureStubController extends BrightonVideoController {
  _GestureStubController({
    required Duration duration,
    required Duration position,
    this.fakeResolvedUri,
    this.fakeIsUsingLocalProxy = false,
    this.fakeMetrics,
  }) : _fakeDuration = duration,
       _fakePosition = position,
       super(sourceUrl: 'asset:///assets/gesture_demo.mp4', autoPlay: true);

  final Duration _fakeDuration;
  Duration _fakePosition;
  final Uri? fakeResolvedUri;
  final bool fakeIsUsingLocalProxy;
  final BrightonPlaybackMetrics? fakeMetrics;
  Duration? lastSeekTarget;

  @override
  bool get isInitialized => true;

  @override
  Duration get duration => _fakeDuration;

  @override
  Duration get position => _fakePosition;

  @override
  Uri? get resolvedPlaybackUri => fakeResolvedUri;

  @override
  bool get isUsingLocalProxy => fakeIsUsingLocalProxy;

  @override
  BrightonPlaybackMetrics get metrics => fakeMetrics ?? super.metrics;

  @override
  Future<void> seekTo(Duration target) async {
    _fakePosition = target;
    lastSeekTarget = target;
    notifyListeners();
  }
}
