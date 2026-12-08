import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';

Future<ui.Image> _createSolidTestImage(Color color) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  if (color.a > 0) {
    canvas.drawRect(const Rect.fromLTWH(0, 0, 8, 8), Paint()..color = color);
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage(8, 8);
  picture.dispose();
  return image;
}

const _testPosterAsset = 'assets/douyin-qiniu-7-cover.jpg';
const _testPosterAssets = <String>[
  'assets/douyin-qiniu-1-cover.jpg',
  'assets/douyin-qiniu-2-cover.jpg',
  'assets/douyin-qiniu-3-cover.jpg',
  'assets/douyin-qiniu-4-cover.jpg',
  'assets/douyin-qiniu-5-cover.jpg',
  'assets/douyin-qiniu-6-cover.jpg',
  'assets/douyin-qiniu-7-cover.jpg',
  'assets/leedon-green-cover.jpg',
  'assets/the-luxurie-cover.jpg',
  'assets/leedon-green-11-cover.jpg',
  'assets/leedon-green-20-cover.jpg',
];

Future<ui.Image> _prepareSnapshot(
  WidgetTester tester, [
  Color color = const Color(0xFF38BDF8),
]) async {
  return (await tester.runAsync(() => _createSolidTestImage(color)))!;
}

Future<void> _backgroundWithSnapshot(
  WidgetTester tester,
  ui.Image snapshot,
) async {
  await tester.runAsync(() async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await Future<void>.value();
    // Wait for the raster readback queued by the lifecycle handler.
    await snapshot.toByteData(format: ui.ImageByteFormat.rawRgba);
  });
  await tester.pump();
}

class _PosterAssetBundle extends CachingAssetBundle {
  @override
  Future<ByteData> load(String key) async {
    if (key == 'AssetManifest.bin') {
      return const StandardMessageCodec().encodeMessage({
        for (final asset in _testPosterAssets)
          asset: [
            {'asset': asset},
          ],
      })!;
    }
    if (_testPosterAssets.contains(key)) {
      return ByteData.sublistView(File('example/$key').readAsBytesSync());
    }
    return rootBundle.load(key);
  }
}

void main() {
  group('BrightonPrewarmFeedView resume snapshot & first-frame handoff', () {
    testWidgets(
      'holds last frame snapshot for item without posterUrl across background trimMemory until verifiable first frame',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final secondInitGate = Completer<void>();
        final pool = BrightonFeedPrewarmPool<String>(
          preloadAhead: 0,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: Uri(
              scheme: 'https',
              host: 'cdn.example',
              path: '/$item.mp4',
            ).toString(),
            autoPlay: autoPlay,
            playerFactory: (uri, headers, type) {
              final list = players[item] ??= [];
              final p = _ResumeTestPlayer(
                uri,
                initGate: item == 'v7' && list.length == 1
                    ? secondInitGate
                    : null,
              );
              list.add(p);
              return p;
            },
          ),
        );

        await pool.setItems(['v7', 'v8']);
        final snapshot = await _prepareSnapshot(tester);
        addTearDown(snapshot.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonPrewarmFeedView<String>(
                pool: pool,
                // Explicitly no posterUrl (matching Item 7).
                posterUrlBuilder: (_) => null,
                snapshotCaptureOverride: (_) async => snapshot.clone(),
                overlayBuilder: (_, item, _, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));
        expect(pool.activeController?.isInitialized, isTrue);

        // Background transition captures snapshot before trimMemory evicts active slot.
        await _backgroundWithSnapshot(tester, snapshot);

        tester.binding.handleMemoryPressure();
        await tester.pump();
        expect(pool.warmSlotCount, 0);

        // Return to foreground: snapshot must immediately cover the viewport (no black screen).
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey('brighton-resume-snapshot-0')),
          findsOneWidget,
        );
        expect(pool.isRecoveringFromBackground, isTrue);

        // Native initialize completes, but first advancing frame has NOT arrived yet:
        // snapshot must stay visible and texture opacity must stay 0.0.
        secondInitGate.complete();
        await tester.pump(const Duration(milliseconds: 40));
        expect(pool.activeController?.isInitialized, isTrue);
        expect(pool.activeController?.hasPlaybackProgress, isFalse);
        expect(
          find.byKey(const ValueKey('brighton-resume-snapshot-0')),
          findsOneWidget,
        );
        final hiddenOpacity = tester.widget<AnimatedOpacity>(
          find
              .descendant(
                of: find.byKey(const ValueKey('brighton-prewarm-page-0')),
                matching: find.byType(AnimatedOpacity),
              )
              .first,
        );
        expect(hiddenOpacity.opacity, 0.0);

        // Verifiable first frame advances -> texture reveals and snapshot is cleared.
        players['v7']!.last.emitPosition(const Duration(milliseconds: 500));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        await tester.pumpAndSettle();
        expect(pool.activeController?.hasPlaybackProgress, isTrue);
        expect(pool.isRecoveringFromBackground, isFalse);
        expect(
          find.byKey(const ValueKey('brighton-resume-snapshot-0')),
          findsNothing,
        );

        await tester.runAsync(() => pool.close());
      },
    );

    testWidgets(
      'keeps poster backdrop without leaking snapshot across page switch',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final pool = BrightonFeedPrewarmPool<String>(
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: Uri(
              scheme: 'https',
              host: 'cdn.example',
              path: '/$item.mp4',
            ).toString(),
            autoPlay: autoPlay,
            playerFactory: (uri, headers, type) {
              final p = _ResumeTestPlayer(uri);
              (players[item] ??= []).add(p);
              return p;
            },
          ),
        );

        await pool.setItems(['v7', 'v8']);
        final pageController = PageController();
        final snapshot = await _prepareSnapshot(tester);
        addTearDown(snapshot.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonPrewarmFeedView<String>(
                pool: pool,
                pageController: pageController,
                posterUrlBuilder: (_) => null,
                snapshotCaptureOverride: (_) async => snapshot.clone(),
                overlayBuilder: (_, item, _, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));

        // Capture snapshot on page 0.
        await _backgroundWithSnapshot(tester, snapshot);
        tester.binding.handleMemoryPressure();
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey('brighton-resume-snapshot-0')),
          findsOneWidget,
        );

        // Swiping to page 1 must immediately clear page 0's snapshot and never show it on page 1.
        pageController.jumpToPage(1);
        await tester.pump(const Duration(milliseconds: 40));
        expect(pool.activeIndex, 1);
        expect(
          find.byKey(const ValueKey('brighton-resume-snapshot-0')),
          findsNothing,
        );
        expect(
          find.byKey(const ValueKey('brighton-resume-snapshot-1')),
          findsNothing,
        );

        pageController.dispose();
        await tester.runAsync(() => pool.close());
      },
    );

    testWidgets(
      'hands off paused restored item cleanly without losing paused position',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final pool = BrightonFeedPrewarmPool<String>(
          preloadAhead: 0,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: Uri(
              scheme: 'https',
              host: 'cdn.example',
              path: '/$item.mp4',
            ).toString(),
            autoPlay: autoPlay,
            playerFactory: (uri, headers, type) {
              final p = _ResumeTestPlayer(uri);
              (players[item] ??= []).add(p);
              return p;
            },
          ),
        );

        await pool.setItems(['v7']);
        final snapshot = await _prepareSnapshot(tester);
        addTearDown(snapshot.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonPrewarmFeedView<String>(
                pool: pool,
                posterUrlBuilder: (_) => null,
                snapshotCaptureOverride: (_) async => snapshot.clone(),
                overlayBuilder: (_, item, _, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));

        // Manually pause at 16s (~53% of 30s).
        await pool.activeController!.pause();
        await pool.activeController!.seekTo(const Duration(seconds: 16));
        await tester.pump(const Duration(milliseconds: 30));
        expect(pool.activeController?.isPlayRequested, isFalse);
        expect(pool.activeController?.position, const Duration(seconds: 16));

        await _backgroundWithSnapshot(tester, snapshot);
        tester.binding.handleMemoryPressure();
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump(const Duration(milliseconds: 40));

        // While still paused, the exact paused snapshot stays on screen rather
        // than swapping to a timer-settled re-decoded frame.
        await tester.pump(const Duration(milliseconds: 500));
        expect(pool.activeController?.isPlayRequested, isFalse);
        expect(pool.activeController?.isPlaying, isFalse);
        expect(pool.activeController?.position, const Duration(seconds: 16));
        expect(
          find.byKey(const ValueKey('brighton-resume-snapshot-0')),
          findsOneWidget,
        );

        // Tapping play resumes from 16s and releases the snapshot promptly.
        await pool.activeController!.play();
        players['v7']!.last.emitPosition(const Duration(milliseconds: 16300));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        await tester.pumpAndSettle();
        expect(pool.activeController?.isPlayRequested, isTrue);
        expect(pool.activeController?.isPlaying, isTrue);
        expect(
          find.byKey(const ValueKey('brighton-resume-snapshot-0')),
          findsNothing,
        );

        await tester.runAsync(() => pool.close());
      },
    );

    testWidgets(
      'rejects transparent or pure-black paused snapshots so bundled posterAsset stays visible through paused settle',
      (tester) async {
        for (final invalidColor in const [
          Color(0x00000000),
          Color(0xFF000000),
        ]) {
          final players = <String, List<_ResumeTestPlayer>>{};
          final secondInitGate = Completer<void>();
          final pool = BrightonFeedPrewarmPool<String>(
            preloadAhead: 0,
            preloadBehind: 0,
            controllerBuilder: (item, autoPlay) => BrightonVideoController(
              sourceUrl: Uri(
                scheme: 'https',
                host: 'cdn.example',
                path: '/$item.mp4',
              ).toString(),
              autoPlay: autoPlay,
              playerFactory: (uri, headers, type) {
                final list = players[item] ??= [];
                final p = _ResumeTestPlayer(
                  uri,
                  initGate: item == 'v7' && list.length == 1
                      ? secondInitGate
                      : null,
                );
                list.add(p);
                return p;
              },
            ),
          );

          await pool.setItems(['v7']);
          final snapshot = await _prepareSnapshot(tester, invalidColor);
          addTearDown(snapshot.dispose);
          await tester.pumpWidget(
            DefaultAssetBundle(
              bundle: _PosterAssetBundle(),
              child: MaterialApp(
                home: Scaffold(
                  body: BrightonPrewarmFeedView<String>(
                    pool: pool,
                    posterUrlBuilder: (_) => null,
                    posterAssetBuilder: (_) => _testPosterAsset,
                    snapshotCaptureOverride: (_) async => snapshot.clone(),
                    overlayBuilder: (_, item, _, _, _) =>
                        const SizedBox.shrink(),
                  ),
                ),
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 40));

          // Pause at 16s before backgrounding.
          await pool.activeController!.pause();
          await pool.activeController!.seekTo(const Duration(seconds: 16));
          await tester.pump(const Duration(milliseconds: 30));

          await _backgroundWithSnapshot(tester, snapshot);

          // Invalid transparent/black snapshot must be rejected and never cover the poster.
          expect(
            find.byKey(const ValueKey('brighton-resume-snapshot-0')),
            findsNothing,
          );
          expect(
            find.byWidgetPredicate(
              (w) =>
                  w is Image &&
                  w.image is AssetImage &&
                  (w.image as AssetImage).assetName == _testPosterAsset,
            ),
            findsOneWidget,
          );

          tester.binding.handleMemoryPressure();
          await tester.pump();
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pump();

          // Even right after native initialize completes on a paused slot,
          // texture stays hidden (opacity 0.0) over the bundled poster until
          // the 90ms paused settle timer finishes.
          secondInitGate.complete();
          await tester.pump(const Duration(milliseconds: 40));
          expect(pool.activeController?.isInitialized, isTrue);
          expect(pool.activeController?.isPlayRequested, isFalse);
          final holdingOpacity = tester.widget<AnimatedOpacity>(
            find
                .descendant(
                  of: find.byKey(const ValueKey('brighton-prewarm-page-0')),
                  matching: find.byType(AnimatedOpacity),
                )
                .first,
          );
          expect(holdingOpacity.opacity, 0.0);

          await tester.pump(const Duration(milliseconds: 120));
          await tester.pump(const Duration(milliseconds: 220));
          final revealedOpacity = tester.widget<AnimatedOpacity>(
            find
                .descendant(
                  of: find.byKey(const ValueKey('brighton-prewarm-page-0')),
                  matching: find.byType(AnimatedOpacity),
                )
                .first,
          );
          expect(revealedOpacity.opacity, 1.0);
          expect(pool.activeController?.isPlayRequested, isFalse);
          expect(pool.activeController?.position, const Duration(seconds: 16));

          await tester.runAsync(() => pool.close());
        }
      },
    );

    testWidgets(
      'reuses item 7 own prior real frame on fast 8->7 reverse swipe + immediate Home without leaking item 8 frame',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final v7SecondInitGate = Completer<void>();
        final pool = BrightonFeedPrewarmPool<String>(
          preloadAhead: 1,
          preloadBehind: 0, // Matches Android 2-slot budget.
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: Uri(
              scheme: 'https',
              host: 'cdn.example',
              path: '/$item.mp4',
            ).toString(),
            autoPlay: autoPlay,
            playerFactory: (uri, headers, type) {
              final list = players[item] ??= [];
              final p = _ResumeTestPlayer(
                uri,
                initGate: item == 'v7' && list.length == 1
                    ? v7SecondInitGate
                    : null,
              );
              list.add(p);
              return p;
            },
          ),
        );

        await pool.setItems(['v7', 'v8']);
        final pageController = PageController();
        final v7Frame = await _prepareSnapshot(tester, const Color(0xFF8B6F4E));
        final v8Frame = await _prepareSnapshot(tester, const Color(0xFF22C55E));

        await tester.pumpWidget(
          DefaultAssetBundle(
            bundle: _PosterAssetBundle(),
            child: MaterialApp(
              home: Scaffold(
                body: BrightonPrewarmFeedView<String>(
                  pool: pool,
                  pageController: pageController,
                  posterUrlBuilder: (_) => null,
                  posterAssetBuilder: (item) =>
                      item == 'v7' ? _testPosterAsset : null,
                  snapshotCaptureOverride: (index) async =>
                      index == 0 ? v7Frame.clone() : v8Frame.clone(),
                  overlayBuilder: (_, item, _, _, _) => const SizedBox.shrink(),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));

        // Watch item 7 advance to 15s so its own real frame is proactively cached.
        players['v7']!.first.emitPosition(const Duration(seconds: 15));
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(milliseconds: 200));
        await tester.runAsync(
          () => v7Frame.toByteData(format: ui.ImageByteFormat.rawRgba),
        );
        await tester.pump();

        // Swipe 7 -> 8 (preloadBehind: 0 evicts item 7 controller after saving 15s).
        pageController.jumpToPage(1);
        await tester.pump(const Duration(milliseconds: 40));
        expect(pool.activeIndex, 1);
        expect(pool.controllerAt(0), isNull);
        expect(pool.savedPositionAt(0), const Duration(seconds: 15));

        // Fast reverse swipe 8 -> 7, then immediately press Home before item 7 initializes.
        pageController.jumpToPage(0);
        await tester.pump(const Duration(milliseconds: 20));
        expect(pool.activeIndex, 0);
        expect(pool.activeController?.isInitialized, isFalse);

        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        await tester.pump();
        tester.binding.handleMemoryPressure();
        await tester.pump();

        // Return to foreground: item 7 must immediately show its OWN prior real
        // frame (v7Frame) matching 15s, NOT v8Frame and NOT falling back to cover.
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump();
        final snapFinder = find.byKey(
          const ValueKey('brighton-resume-snapshot-0'),
        );
        expect(snapFinder, findsOneWidget);
        final rawImage = tester.widget<RawImage>(snapFinder);
        expect(rawImage.image!.isCloneOf(v7Frame), isTrue);
        expect(rawImage.image!.isCloneOf(v8Frame), isFalse);

        // Complete init and advance item 7 past 15s -> live video reveals cleanly.
        v7SecondInitGate.complete();
        await tester.pump(const Duration(milliseconds: 40));
        expect(pool.activeController?.position, const Duration(seconds: 15));
        players['v7']!.last.emitPosition(const Duration(milliseconds: 15400));
        await tester.pump(const Duration(milliseconds: 220));
        await tester.pumpAndSettle();
        expect(pool.activeController?.isPlayRequested, isTrue);
        expect(snapFinder, findsNothing);

        pageController.dispose();
        await tester.runAsync(() => pool.close());
        v7Frame.dispose();
        v8Frame.dispose();
      },
    );

    testWidgets(
      'preserves foreground-captured real frame when paused inactive readback fails and reveals on native renderedFirstFrame',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final frameSource = _FakeFrameSource();
        final digest = 'a' * 64;
        final pool = BrightonFeedPrewarmPool<String>(
          preloadAhead: 0,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: Uri(
              scheme: 'https',
              host: 'cdn.example',
              path: '/$item.mp4',
            ).toString(),
            autoPlay: autoPlay,
            frameBinding: BrightonFrameBinding(
              source: frameSource,
              resourceDigest: digest,
            ),
            playerFactory: (uri, headers, type) {
              final p = _ResumeTestPlayer(uri);
              (players[item] ??= []).add(p);
              return p;
            },
          ),
        );

        await pool.setItems(['v7']);
        final liveFrame = await _prepareSnapshot(
          tester,
          const Color(0xFF9C7A54),
        );
        final invalidPausedReadback = await _prepareSnapshot(
          tester,
          const Color(0x00000000),
        );
        var returnInvalidOnCapture = false;

        await tester.pumpWidget(
          DefaultAssetBundle(
            bundle: _PosterAssetBundle(),
            child: MaterialApp(
              home: Scaffold(
                body: BrightonPrewarmFeedView<String>(
                  pool: pool,
                  posterUrlBuilder: (_) => null,
                  posterAssetBuilder: (_) => _testPosterAsset,
                  snapshotCaptureOverride: (_) async => returnInvalidOnCapture
                      ? invalidPausedReadback.clone()
                      : liveFrame.clone(),
                  overlayBuilder: (_, item, _, _, _) => const SizedBox.shrink(),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));

        // Advance playback so foreground proactive capture stores the real frame.
        players['v7']!.first.emitPosition(const Duration(seconds: 16));
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(milliseconds: 200));
        await tester.runAsync(
          () => liveFrame.toByteData(format: ui.ImageByteFormat.rawRgba),
        );
        await tester.pump();

        // User pauses at 16s; simulate Android returning transparent readback while paused.
        returnInvalidOnCapture = true;
        await pool.activeController!.pause();
        await tester.pump(const Duration(milliseconds: 80));

        await _backgroundWithSnapshot(tester, invalidPausedReadback);
        tester.binding.handleMemoryPressure();
        await tester.pump();

        // Return to foreground: prior valid real frame must be preserved (not replaced by cover).
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump(const Duration(milliseconds: 40));
        final snapFinder = find.byKey(
          const ValueKey('brighton-resume-snapshot-0'),
        );
        expect(snapFinder, findsOneWidget);
        expect(
          tester.widget<RawImage>(snapFinder).image!.isCloneOf(liveFrame),
          isTrue,
        );
        expect(pool.activeController?.isInitialized, isTrue);
        expect(pool.activeController?.isPlayRequested, isFalse);

        // Early frame-0 renderedFirstFrame without PTS must NOT prematurely
        // reveal a paused seek-restored player before the target frame arrives.
        expect(frameSource.emitRenderedFirstFrame(players['v7']!.last), isTrue);
        await tester.idle();
        await tester.pump();
        final holdingOpacity = tester.widget<AnimatedOpacity>(
          find
              .descendant(
                of: find.byKey(const ValueKey('brighton-prewarm-page-0')),
                matching: find.byType(AnimatedOpacity),
              )
              .first,
        );
        expect(holdingOpacity.opacity, 0.0);

        // Emit PTS-verified aboutToRender for the seeked 16s paused frame -> reveals immediately.
        expect(
          frameSource.emitAboutToRender(
            players['v7']!.last,
            pts: const Duration(seconds: 16),
          ),
          isTrue,
        );
        await tester.idle();
        await tester.pump();
        final revealedOpacity = tester.widget<AnimatedOpacity>(
          find
              .descendant(
                of: find.byKey(const ValueKey('brighton-prewarm-page-0')),
                matching: find.byType(AnimatedOpacity),
              )
              .first,
        );
        expect(revealedOpacity.opacity, 1.0);
        await tester.pumpAndSettle();
        expect(pool.activeController?.isPlayRequested, isFalse);
        expect(pool.activeController?.position, const Duration(seconds: 16));
        expect(snapFinder, findsNothing);

        frameSource.dispose();
        await tester.runAsync(() => pool.close());
        liveFrame.dispose();
        invalidPausedReadback.dispose();
      },
    );

    testWidgets(
      'short-drag past 50% with bounce-back keeps active page continuous without evicting or restarting',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final committedPages = <int>[];
        final pool = BrightonFeedPrewarmPool<String>(
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: Uri(
              scheme: 'https',
              host: 'cdn.example',
              path: '/$item.mp4',
            ).toString(),
            autoPlay: autoPlay,
            playerFactory: (uri, headers, type) {
              final p = _ResumeTestPlayer(uri);
              (players[item] ??= []).add(p);
              return p;
            },
          ),
        );

        await pool.setItems(['v7', 'v8']);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonPrewarmFeedView<String>(
                pool: pool,
                onPageChanged: committedPages.add,
                overlayBuilder: (_, item, _, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));
        final originalController = pool.activeController!;
        players['v7']!.first.emitPosition(const Duration(seconds: 12));
        await tester.pump();

        // Drag up >55% of viewport height (crosses PageView's 50% candidate
        // threshold), then drag back down before lifting finger so it bounces back.
        final pageView = find.byType(PageView);
        final height = tester.getSize(pageView).height;
        final gesture = await tester.startGesture(tester.getCenter(pageView));
        await gesture.moveBy(Offset(0, -height * 0.56));
        await tester.pump();
        // Still dragging: must NOT have committed page 1 or evicted v7.
        expect(pool.activeIndex, 0);
        expect(identical(pool.activeController, originalController), isTrue);
        expect(committedPages, isEmpty);

        await gesture.moveBy(Offset(0, height * 0.45));
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();

        // Settled back on page 0: same controller, uninterrupted playback & 12s position.
        expect(pool.activeIndex, 0);
        expect(committedPages, isEmpty);
        expect(identical(pool.activeController, originalController), isTrue);
        expect(players['v7']!.length, 1);
        expect(originalController.isPlayRequested, isTrue);
        expect(originalController.position, const Duration(seconds: 12));

        await tester.runAsync(() => pool.close());
      },
    );

    testWidgets(
      'a completed swipe keeps the outgoing readback for an immediate return',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final pendingReadback = Completer<ui.Image?>();
        final pendingRestore = Completer<void>();
        final captureIndices = <int>[];
        final snapshot = await _prepareSnapshot(tester);
        final pageController = PageController();
        final pool = BrightonFeedPrewarmPool<String>(
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: Uri.https('cdn.example', '/$item.mp4').toString(),
            autoPlay: autoPlay,
            playerFactory: (uri, headers, type) {
              final list = players[item] ??= [];
              final player = _ResumeTestPlayer(
                uri,
                initGate: item == 'v6' && list.isNotEmpty
                    ? pendingRestore
                    : null,
              );
              list.add(player);
              return player;
            },
          ),
        );
        await pool.setItems(['v6', 'v7']);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonPrewarmFeedView<String>(
                pool: pool,
                pageController: pageController,
                snapshotCaptureOverride: (index) {
                  captureIndices.add(index);
                  return index == 0
                      ? pendingReadback.future
                      : Future<ui.Image?>.value();
                },
                overlayBuilder: (_, _, _, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pump();
        players['v6']!.first.emitPosition(const Duration(seconds: 1));
        await tester.pump();
        expect(captureIndices, isEmpty);

        final page = find.byType(PageView);
        final height = tester.getSize(page).height;
        final swipe = await tester.startGesture(tester.getCenter(page));
        await swipe.moveBy(Offset(0, -height * .78));
        await tester.pump();
        expect(pool.activeIndex, 0);
        expect(captureIndices, [0]);

        await swipe.up();
        await tester.pumpAndSettle();
        expect(pool.activeIndex, 1);
        pendingReadback.complete(snapshot.clone());
        await tester.pump();
        await tester.runAsync(
          () => snapshot.toByteData(format: ui.ImageByteFormat.rawRgba),
        );
        await tester.pump();

        pageController.jumpToPage(0);
        await tester.pump(const Duration(milliseconds: 40));
        expect(pool.activeIndex, 0);
        expect(pool.activeRestoreTargetPosition, const Duration(seconds: 1));
        expect(
          find.byKey(const ValueKey('brighton-resume-snapshot-0')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('brighton-resume-snapshot-1')),
          findsNothing,
        );

        pendingRestore.complete();
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        pageController.dispose();
        await tester.runAsync(() => pool.close());
        snapshot.dispose();
      },
    );

    testWidgets(
      '7->8->7 page return holds matching real frame until target-verified PTS frame arrives and rejects frame-0',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final frameSource = _FakeFrameSource();
        final digest = 'b' * 64;
        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: Uri(
              scheme: 'https',
              host: 'cdn.example',
              path: '/$item.mp4',
            ).toString(),
            autoPlay: autoPlay,
            frameBinding: BrightonFrameBinding(
              source: frameSource,
              resourceDigest: digest,
            ),
            playerFactory: (uri, headers, type) {
              final p = _ResumeTestPlayer(uri);
              (players[item] ??= []).add(p);
              return p;
            },
          ),
        );

        await pool.setItems(['v7', 'v8']);
        final pageController = PageController();
        final v7Frame = await _prepareSnapshot(tester, const Color(0xFF8B6F4E));

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonPrewarmFeedView<String>(
                pool: pool,
                pageController: pageController,
                snapshotCaptureOverride: (index) async =>
                    index == 0 ? v7Frame.clone() : null,
                overlayBuilder: (_, item, _, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));

        // Advance item 7 to 15s and proactively cache its matching 15s real frame.
        players['v7']!.first.emitPosition(const Duration(seconds: 15));
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(milliseconds: 200));
        await tester.runAsync(
          () => v7Frame.toByteData(format: ui.ImageByteFormat.rawRgba),
        );
        await tester.pump();

        // Complete 7 -> 8 -> 7.
        pageController.jumpToPage(1);
        await tester.pump(const Duration(milliseconds: 40));
        expect(pool.savedPositionAt(0), const Duration(seconds: 15));

        pageController.jumpToPage(0);
        await tester.pump(const Duration(milliseconds: 40));
        final snapFinder = find.byKey(
          const ValueKey('brighton-resume-snapshot-0'),
        );
        expect(snapFinder, findsOneWidget);
        expect(pool.activeController?.isPlayRequested, isTrue);
        expect(pool.activeController?.position, const Duration(seconds: 15));

        // Frame-0 renderedFirstFrame and off-target aboutToRender(0s) must NOT reveal.
        expect(frameSource.emitRenderedFirstFrame(players['v7']!.last), isTrue);
        expect(
          frameSource.emitAboutToRender(
            players['v7']!.last,
            pts: Duration.zero,
          ),
          isTrue,
        );
        await tester.idle();
        await tester.pump();
        final hiddenOpacity = tester.widget<AnimatedOpacity>(
          find
              .descendant(
                of: find.byKey(const ValueKey('brighton-prewarm-page-0')),
                matching: find.byType(AnimatedOpacity),
              )
              .first,
        );
        expect(hiddenOpacity.opacity, 0.0);

        // Target-verified aboutToRender(15s) reveals live playback cleanly.
        expect(
          frameSource.emitAboutToRender(
            players['v7']!.last,
            pts: const Duration(seconds: 15),
          ),
          isTrue,
        );
        await tester.idle();
        await tester.pump();
        await tester.pumpAndSettle();
        expect(snapFinder, findsNothing);
        expect(pool.activeController?.isPlayRequested, isTrue);
        expect(pool.activeController?.position, const Duration(seconds: 15));

        pageController.dispose();
        frameSource.dispose();
        await tester.runAsync(() => pool.close());
        v7Frame.dispose();
      },
    );

    testWidgets(
      'played frames become visible after a completed restore crosses the loop point',
      (tester) async {
        final players = <_ResumeTestPlayer>[];
        final frames = _FakeFrameSource();
        final pool = BrightonFeedPrewarmPool<String>(
          preloadAhead: 0,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: 'https://cdn.example/$item.mp4',
            autoPlay: autoPlay,
            loop: true,
            frameBinding: BrightonFrameBinding(
              source: frames,
              resourceDigest: 'c' * 64,
            ),
            playerFactory: (uri, headers, type) {
              final player = _ResumeTestPlayer(uri);
              players.add(player);
              return player;
            },
          ),
        );
        await pool.setItems(['item7']);
        final snapshot = await _prepareSnapshot(tester);
        await tester.pumpWidget(
          MaterialApp(
            home: BrightonPrewarmFeedView<String>(
              pool: pool,
              snapshotCaptureOverride: (_) async => snapshot.clone(),
              overlayBuilder: (_, _, _, _, _) => const SizedBox.shrink(),
            ),
          ),
        );
        await tester.pump();
        const restore = Duration(milliseconds: 29800);
        players.single.emitPosition(restore);
        await tester.pump();
        await _backgroundWithSnapshot(tester, snapshot);
        pool.trimMemory(evictActiveWhenBackground: true);
        await tester.pumpAndSettle();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
        expect(players, hasLength(2));
        final player = players.last;
        expect(player.value.position, restore);
        expect(player.value.isPlaying, isTrue);
        final heldFrame = find.byKey(
          const ValueKey('brighton-resume-snapshot-0'),
        );
        expect(heldFrame, findsOneWidget);

        // A first-frame event without a PTS still cannot verify the restore.
        expect(frames.emitRenderedFirstFrame(player), isTrue);
        await tester.pumpAndSettle();
        expect(heldFrame, findsOneWidget);

        // The first poll lands after a loop. A clock jump alone is ambiguous.
        player.emitPosition(const Duration(milliseconds: 60));
        await tester.pump(const Duration(milliseconds: 180));
        expect(heldFrame, findsOneWidget);

        // Fresh progress after the successful restore must end the hold.
        player.emitPosition(const Duration(milliseconds: 180));
        expect(pool.activeController?.hasAdvancedAfterRestore(restore), isTrue);
        await tester.pump(const Duration(milliseconds: 180));
        await tester.pumpAndSettle();
        expect(heldFrame, findsNothing);
        expect(player.value.isPlaying, isTrue);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => pool.close());
        frames.dispose();
        snapshot.dispose();
      },
    );

    testWidgets(
      'keeps exact paused snapshot over slightly earlier native keyframe on foreground return, and releases on play or paused scrub',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final frameSource = _FakeFrameSource();
        final digest = 'c' * 64;
        final pool = BrightonFeedPrewarmPool<String>(
          preloadAhead: 0,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: Uri(
              scheme: 'https',
              host: 'cdn.example',
              path: '/$item.mp4',
            ).toString(),
            autoPlay: autoPlay,
            frameBinding: BrightonFrameBinding(
              source: frameSource,
              resourceDigest: digest,
            ),
            playerFactory: (uri, headers, type) {
              final p = _ResumeTestPlayer(uri);
              (players[item] ??= []).add(p);
              return p;
            },
          ),
        );

        await pool.setItems(['v7']);
        final pausedSnap = await _prepareSnapshot(
          tester,
          const Color(0xFFB48A60),
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonPrewarmFeedView<String>(
                pool: pool,
                posterUrlBuilder: (_) => null,
                snapshotCaptureOverride: (_) async => pausedSnap.clone(),
                overlayBuilder: (_, item, _, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));

        // Pause at 3.65s without scrubbing, then background + trimMemory + resume.
        players['v7']!.first.emitPosition(const Duration(milliseconds: 3650));
        await tester.pump();
        await pool.activeController!.pause();
        await tester.pump(const Duration(milliseconds: 40));
        await _backgroundWithSnapshot(tester, pausedSnap);
        tester.binding.handleMemoryPressure();
        await tester.pump();

        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump(const Duration(milliseconds: 40));
        expect(pool.activeController?.isInitialized, isTrue);
        expect(pool.activeController?.isPlayRequested, isFalse);
        expect(
          pool.activeController?.position,
          const Duration(milliseconds: 3650),
        );

        final snapFinder = find.byKey(
          const ValueKey('brighton-resume-snapshot-0'),
        );
        AnimatedOpacity textureOpacity() => tester.widget<AnimatedOpacity>(
          find
              .descendant(
                of: find.byKey(const ValueKey('brighton-prewarm-page-0')),
                matching: find.byType(AnimatedOpacity),
              )
              .first,
        );

        // Recreated native player emits a nearby but ~0.10s earlier keyframe (3.55s),
        // and time advances past the 450ms settle window: exact paused snapshot must
        // remain visible and texture opacity must stay 0.0.
        expect(
          frameSource.emitAboutToRender(
            players['v7']!.last,
            pts: const Duration(milliseconds: 3550),
          ),
          isTrue,
        );
        await tester.idle();
        await tester.pump(const Duration(milliseconds: 600));
        expect(snapFinder, findsOneWidget);
        expect(textureOpacity().opacity, 0.0);
        expect(pool.activeController?.isPlaying, isFalse);
        expect(
          pool.activeController?.position,
          const Duration(milliseconds: 3650),
        );

        // 1) Active play tap releases the paused snapshot immediately and resumes.
        await pool.activeController!.play();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        await tester.pumpAndSettle();
        expect(pool.activeController?.isPlayRequested, isTrue);
        expect(pool.activeController?.isPlaying, isTrue);
        expect(textureOpacity().opacity, 1.0);
        expect(snapFinder, findsNothing);

        // 2) Pause again at 4.15s -> background + trimMemory + resume -> early 4.05s
        // native frame must still NOT overwrite the paused snapshot, but an active
        // paused scrub to 2.20s MUST update and reveal the new scrubbed frame.
        players['v7']!.last.emitPosition(const Duration(milliseconds: 4150));
        await tester.pump();
        await pool.activeController!.pause();
        await tester.pump(const Duration(milliseconds: 40));
        await _backgroundWithSnapshot(tester, pausedSnap);
        tester.binding.handleMemoryPressure();
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pump(const Duration(milliseconds: 40));
        expect(
          frameSource.emitAboutToRender(
            players['v7']!.last,
            pts: const Duration(milliseconds: 4050),
          ),
          isTrue,
        );
        await tester.idle();
        await tester.pump(const Duration(milliseconds: 600));
        expect(snapFinder, findsOneWidget);
        expect(textureOpacity().opacity, 0.0);

        // Active paused scrub to 2.20s unlocks snapshot and reveals new frame.
        await pool.activeController!.seekTo(const Duration(milliseconds: 2200));
        await tester.pump(const Duration(milliseconds: 40));
        expect(
          frameSource.emitAboutToRender(
            players['v7']!.last,
            pts: const Duration(milliseconds: 2200),
          ),
          isTrue,
        );
        await tester.idle();
        await tester.pump();
        await tester.pumpAndSettle();
        expect(pool.activeController?.isPlayRequested, isFalse);
        expect(
          pool.activeController?.position,
          const Duration(milliseconds: 2200),
        );
        expect(textureOpacity().opacity, 1.0);
        expect(snapFinder, findsNothing);

        frameSource.dispose();
        await tester.runAsync(() => pool.close());
        pausedSnap.dispose();
      },
    );

    testWidgets(
      'short-clip foreground restore crossing loop boundary on first tick marks progress and reveals live texture',
      (tester) async {
        final players = <_ResumeTestPlayer>[];
        final pool = BrightonFeedPrewarmPool<String>(
          preloadAhead: 0,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: 'https://cdn.example/$item.mp4',
            autoPlay: autoPlay,
            loop: true,
            playerFactory: (uri, headers, type) {
              final player = _ResumeTestPlayer(uri);
              players.add(player);
              return player;
            },
          ),
        );
        await pool.setItems(['item7']);
        final snapshot = await _prepareSnapshot(tester);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonPrewarmFeedView<String>(
                pool: pool,
                posterUrlBuilder: (_) => null,
                snapshotCaptureOverride: (_) async => snapshot.clone(),
                overlayBuilder: (_, _, _, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pump();
        // Position right near the end of the 30s clip before backgrounding.
        const restore = Duration(milliseconds: 29500);
        players.single.emitPosition(restore);
        await tester.pump();
        await _backgroundWithSnapshot(tester, snapshot);
        pool.trimMemory(evictActiveWhenBackground: true);
        await tester.pumpAndSettle();

        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
        expect(players, hasLength(2));
        final restoredPlayer = players.last;
        expect(restoredPlayer.value.position, restore);
        expect(restoredPlayer.value.isPlaying, isTrue);
        final heldFrame = find.byKey(
          const ValueKey('brighton-resume-snapshot-0'),
        );
        expect(heldFrame, findsOneWidget);

        // First playing position update wraps directly across the loop boundary
        // (29.5s -> 0.12s): controller must recognize looped advance and reveal.
        restoredPlayer.emitPosition(const Duration(milliseconds: 120));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        await tester.pumpAndSettle();
        expect(pool.activeController?.hasPlaybackProgress, isTrue);
        expect(heldFrame, findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => pool.close());
        snapshot.dispose();
      },
    );

    testWidgets(
      'consecutive swipes do not block or discard an in-flight snapshot belonging to the outgoing no-poster item',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final v6ReadbackGate = Completer<ui.Image?>();
        final v6RestoreGate = Completer<void>();
        final v6Snap = await _prepareSnapshot(tester, const Color(0xFF38BDF8));
        final v7Snap = await _prepareSnapshot(tester, const Color(0xFF22C55E));
        final captureCalls = <int>[];
        final pageController = PageController();
        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: 'https://cdn.example/$item.mp4',
            autoPlay: autoPlay,
            playerFactory: (uri, headers, type) {
              final list = players[item] ??= [];
              final p = _ResumeTestPlayer(
                uri,
                initGate: item == 'v6' && list.isNotEmpty
                    ? v6RestoreGate
                    : null,
              );
              list.add(p);
              return p;
            },
          ),
        );

        await pool.setItems(['v6', 'v7', 'v8']);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonPrewarmFeedView<String>(
                pool: pool,
                pageController: pageController,
                posterUrlBuilder: (_) => null,
                snapshotCaptureOverride: (index) {
                  captureCalls.add(index);
                  if (index == 0) return v6ReadbackGate.future;
                  if (index == 1) {
                    return Future<ui.Image?>.value(v7Snap.clone());
                  }
                  return Future<ui.Image?>.value();
                },
                overlayBuilder: (_, _, _, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pump();
        players['v6']!.first.emitPosition(const Duration(seconds: 4));
        await tester.pump();

        // Swipe v6 -> v7 starts v6's in-flight readback.
        pageController.jumpToPage(1);
        await tester.pump();
        expect(pool.activeIndex, 1);
        expect(captureCalls, [0]);

        // Immediately swipe v7 -> v8 while v6's readback is STILL in-flight:
        // v7's own capture must not be blocked AND must not discard v6's readback.
        players['v7']!.first.emitPosition(const Duration(seconds: 2));
        await tester.pump();
        pageController.jumpToPage(2);
        await tester.pump();
        expect(pool.activeIndex, 2);
        expect(captureCalls, [0, 1]);

        // Now v6's in-flight readback completes after consecutive page turns.
        v6ReadbackGate.complete(v6Snap.clone());
        await tester.pump();
        await tester.runAsync(
          () => v6Snap.toByteData(format: ui.ImageByteFormat.rawRgba),
        );
        await tester.pump();

        // Fast return to v6 (no poster, decoder still initializing) must show v6's snapshot.
        pageController.jumpToPage(0);
        await tester.pump(const Duration(milliseconds: 20));
        final snapFinder = find.byKey(
          const ValueKey('brighton-resume-snapshot-0'),
        );
        expect(snapFinder, findsOneWidget);
        expect(
          tester.widget<RawImage>(snapFinder).image!.isCloneOf(v6Snap),
          isTrue,
        );

        v6RestoreGate.complete();
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        pageController.dispose();
        await tester.runAsync(() => pool.close());
        v6Snap.dispose();
        v7Snap.dispose();
      },
    );

    testWidgets(
      'reuses stale playing snapshot (>3s older) and prevents borderline near-black readback from overwriting a clear snapshot on fast return',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final v6RestoreGate = Completer<void>();
        final clearSnap = await _prepareSnapshot(
          tester,
          const Color(0xFF60A5FA),
        );
        // Borderline near-black image: 1 row of dim gray (rgb=20) on 12x12 black
        // passes minimal nonDarkCount (1/12 >= 5%) but has low nonDarkRatio & luma.
        final nearBlackSnap = (await tester.runAsync(() async {
          final recorder = ui.PictureRecorder();
          final canvas = Canvas(recorder);
          canvas.drawRect(
            const Rect.fromLTWH(0, 0, 12, 12),
            Paint()..color = const Color(0xFF000000),
          );
          canvas.drawRect(
            const Rect.fromLTWH(0, 0, 12, 1),
            Paint()..color = const Color(0xFF141414),
          );
          final picture = recorder.endRecording();
          final image = await picture.toImage(12, 12);
          picture.dispose();
          return image;
        }))!;
        var emitNearBlack = false;
        final pageController = PageController();
        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: 'https://cdn.example/$item.mp4',
            autoPlay: autoPlay,
            playerFactory: (uri, headers, type) {
              final list = players[item] ??= [];
              final p = _ResumeTestPlayer(
                uri,
                initGate: item == 'v6' && list.isNotEmpty
                    ? v6RestoreGate
                    : null,
              );
              list.add(p);
              return p;
            },
          ),
        );

        await pool.setItems(['v6', 'v7']);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonPrewarmFeedView<String>(
                pool: pool,
                pageController: pageController,
                posterUrlBuilder: (_) => null,
                snapshotCaptureOverride: (_) async =>
                    emitNearBlack ? nearBlackSnap.clone() : clearSnap.clone(),
                overlayBuilder: (_, _, _, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pump();

        // Capture a clear snapshot at 2s.
        players['v6']!.first.emitPosition(const Duration(seconds: 2));
        await tester.pump(const Duration(milliseconds: 200));
        // The position notification is throttled and starts the capture timer.
        await tester.pump(const Duration(milliseconds: 200));
        await tester.runAsync(
          () => clearSnap.toByteData(format: ui.ImageByteFormat.rawRgba),
        );
        await tester.pump();

        // Advance to 8s (>3s past 2s snapshot) while readback degrades to near-black.
        emitNearBlack = true;
        players['v6']!.first.emitPosition(const Duration(seconds: 8));
        await tester.pump(const Duration(milliseconds: 200));
        await tester.runAsync(
          () => nearBlackSnap.toByteData(format: ui.ImageByteFormat.rawRgba),
        );
        await tester.pump();

        // Leave v6 (saves 8s, evicts v6 decoder) and immediately return to v6.
        pageController.jumpToPage(1);
        await tester.pump(const Duration(milliseconds: 30));
        expect(pool.savedPositionAt(0), const Duration(seconds: 8));

        pageController.jumpToPage(0);
        await tester.pump(const Duration(milliseconds: 20));
        final snapFinder = find.byKey(
          const ValueKey('brighton-resume-snapshot-0'),
        );
        // Must still show the original clear snapshot (neither expired at >3s
        // nor overwritten by the borderline near-black readback).
        expect(snapFinder, findsOneWidget);
        expect(
          tester.widget<RawImage>(snapFinder).image!.isCloneOf(clearSnap),
          isTrue,
        );

        v6RestoreGate.complete();
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        pageController.dispose();
        await tester.runAsync(() => pool.close());
        clearSnap.dispose();
        nearBlackSnap.dispose();
      },
    );

    test(
      'example feed_samples.json bundles distinct local posterAsset files for items 1-8, 10, 11, and 20 without 404 posterUrls',
      () {
        final raw = File('example/assets/feed_samples.json').readAsStringSync();
        final rows = (jsonDecode(raw) as List<dynamic>)
            .cast<Map<String, dynamic>>();
        final pubspec = File('example/pubspec.yaml').readAsStringSync();
        const expectedAssets = <int, String>{
          0: 'assets/douyin-qiniu-1-cover.jpg',
          1: 'assets/douyin-qiniu-2-cover.jpg',
          2: 'assets/douyin-qiniu-3-cover.jpg',
          3: 'assets/douyin-qiniu-4-cover.jpg',
          4: 'assets/douyin-qiniu-5-cover.jpg',
          5: 'assets/douyin-qiniu-6-cover.jpg',
          6: 'assets/douyin-qiniu-7-cover.jpg',
          7: 'assets/leedon-green-cover.jpg',
          9: 'assets/the-luxurie-cover.jpg',
          10: 'assets/leedon-green-11-cover.jpg',
          19: 'assets/leedon-green-20-cover.jpg',
        };
        final seenContent = <String>{};
        for (final entry in expectedAssets.entries) {
          final row = rows[entry.key];
          expect(row['posterAsset'], entry.value);
          expect(row['posterUrl'], isNull);
          expect(pubspec, contains(entry.value));
          final file = File('example/${entry.value}');
          expect(file.existsSync(), isTrue, reason: '${entry.value} missing');
          final bytes = file.readAsBytesSync();
          expect(bytes.length, greaterThan(1024));
          // Each bundled cover must come from its own video (no reuse of Item 8).
          final digestKey = base64Encode(bytes);
          expect(
            seenContent.add(digestKey),
            isTrue,
            reason: 'Duplicate cover bytes for ${entry.value}',
          );
        }
      },
    );

    testWidgets(
      'item 6 shows bundled posterAsset on cold swipe-back and prioritizes own recent snapshot after playback eviction',
      (tester) async {
        const item6Asset = 'assets/douyin-qiniu-6-cover.jpg';
        const item7Asset = 'assets/douyin-qiniu-7-cover.jpg';
        final players = <String, List<_ResumeTestPlayer>>{};
        final item6ColdGate = Completer<void>();
        final item6SecondGate = Completer<void>();
        var item6HasLeftAfterPlayback = false;
        final item6Snap = await _prepareSnapshot(
          tester,
          const Color(0xFF38BDF8),
        );
        final pageController = PageController();
        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: 'https://cdn.example/$item.mp4',
            autoPlay: autoPlay,
            playerFactory: (uri, headers, type) {
              final list = players[item] ??= [];
              final p = _ResumeTestPlayer(
                uri,
                initGate: item == 'v6'
                    ? (item6HasLeftAfterPlayback
                          ? item6SecondGate
                          : item6ColdGate)
                    : null,
              );
              list.add(p);
              return p;
            },
          ),
        );

        await pool.setItems(['v6', 'v7']);
        await tester.pumpWidget(
          DefaultAssetBundle(
            bundle: _PosterAssetBundle(),
            child: MaterialApp(
              home: Scaffold(
                body: BrightonPrewarmFeedView<String>(
                  pool: pool,
                  pageController: pageController,
                  posterUrlBuilder: (_) => null,
                  posterAssetBuilder: (item) =>
                      item == 'v6' ? item6Asset : item7Asset,
                  snapshotCaptureOverride: (index) async =>
                      index == 0 ? item6Snap.clone() : null,
                  overlayBuilder: (_, _, _, _, _) => const SizedBox.shrink(),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // Case 1: Cold (never decoded) swipe 6 -> 7 -> 6 shows item 6's own posterAsset.
        pageController.jumpToPage(1);
        await tester.pump(const Duration(milliseconds: 20));
        pageController.jumpToPage(0);
        await tester.pump(const Duration(milliseconds: 20));
        expect(
          find.byKey(const ValueKey('brighton-resume-snapshot-0')),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('brighton-prewarm-page-0')),
            matching: find.byWidgetPredicate(
              (w) =>
                  w is Image &&
                  w.fit == BoxFit.contain &&
                  w.image is AssetImage &&
                  (w.image as AssetImage).assetName == item6Asset,
            ),
          ),
          findsOneWidget,
        );

        // Case 2: Item 6 decodes, plays to 6s, caches snapshot, is evicted on 6->7,
        // then swiped back: prioritizes item 6's own snapshot & resumes from 6s.
        item6ColdGate.complete();
        await tester.pump(const Duration(milliseconds: 40));
        players['v6']!.last.emitPosition(const Duration(seconds: 6));
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(milliseconds: 200));
        await tester.runAsync(
          () => item6Snap.toByteData(format: ui.ImageByteFormat.rawRgba),
        );
        await tester.pump();

        item6HasLeftAfterPlayback = true;
        pageController.jumpToPage(1);
        await tester.pump(const Duration(milliseconds: 30));
        expect(pool.controllerAt(0), isNull);
        expect(pool.savedPositionAt(0), const Duration(seconds: 6));

        pageController.jumpToPage(0);
        await tester.pump(const Duration(milliseconds: 20));
        expect(pool.activeRestoreTargetPosition, const Duration(seconds: 6));
        final snapFinder = find.byKey(
          const ValueKey('brighton-resume-snapshot-0'),
        );
        expect(snapFinder, findsOneWidget);
        expect(
          tester.widget<RawImage>(snapFinder).image!.isCloneOf(item6Snap),
          isTrue,
        );

        item6SecondGate.complete();
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        pageController.dispose();
        await tester.runAsync(() => pool.close());
        item6Snap.dispose();
      },
    );

    testWidgets(
      'fills landscape letterbox gaps with each page own dimmed cover only while scrolling and restores BoxFit.contain once settled',
      (tester) async {
        const item8Asset = 'assets/leedon-green-cover.jpg';
        const item9Asset = 'assets/leedon-green-11-cover.jpg';
        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: 'https://cdn.example/$item.mp4',
            autoPlay: autoPlay,
            playerFactory: (uri, headers, type) => _ResumeTestPlayer(uri),
          ),
        );
        await pool.setItems(['v8', 'v9']);
        await tester.pumpWidget(
          DefaultAssetBundle(
            bundle: _PosterAssetBundle(),
            child: MaterialApp(
              home: Scaffold(
                body: BrightonPrewarmFeedView<String>(
                  pool: pool,
                  fit: BoxFit.contain,
                  posterUrlBuilder: (_) => null,
                  posterAssetBuilder: (item) =>
                      item == 'v8' ? item8Asset : item9Asset,
                  overlayBuilder: (_, _, _, _, _) => const SizedBox.shrink(),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));

        // Settled: no ambient cover backdrop mounted (pure BoxFit.contain framing).
        expect(
          find.byKey(const ValueKey('brighton-scroll-ambient-backdrop-0')),
          findsNothing,
        );

        // Mid-swipe between two landscape pages: ambient backdrop fills each page's
        // top/bottom letterbox area with its own cover.
        final pageView = find.byType(PageView);
        final height = tester.getSize(pageView).height;
        final gesture = await tester.startGesture(tester.getCenter(pageView));
        await gesture.moveBy(Offset(0, -height * 0.45));
        await tester.pump(const Duration(milliseconds: 40));
        final ambient0 = find.byKey(
          const ValueKey('brighton-scroll-ambient-backdrop-0'),
        );
        final ambient1 = find.byKey(
          const ValueKey('brighton-scroll-ambient-backdrop-1'),
        );
        expect(ambient0, findsOneWidget);
        expect(ambient1, findsOneWidget);
        // Ambient fill must be heavily blurred (ImageFiltered) rather than
        // rendering a sharp duplicate BrightonFeedPosterBackdrop behind video.
        expect(
          find.descendant(of: ambient0, matching: find.byType(ImageFiltered)),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: ambient0,
            matching: find.byType(BrightonFeedPosterBackdrop),
          ),
          findsNothing,
        );

        // Finish swipe and settle -> ambient wash fades out and unmounts cleanly.
        await gesture.moveBy(Offset(0, -height * 0.35));
        await gesture.up();
        await tester.pumpAndSettle();
        expect(pool.activeIndex, 1);
        expect(ambient0, findsNothing);
        expect(ambient1, findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => pool.close());
      },
    );

    testWidgets(
      'uses lightweight snapshot-tinted gradient without ImageFiltered or Opacity while scrolling on iOS',
      (tester) async {
        const item8Asset = 'assets/leedon-green-cover.jpg';
        const item9Asset = 'assets/leedon-green-11-cover.jpg';
        final players = <String, List<_ResumeTestPlayer>>{};
        final v8Snap = await _prepareSnapshot(tester, const Color(0xFF38BDF8));
        addTearDown(v8Snap.dispose);
        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: 'https://cdn.example/$item.mp4',
            autoPlay: autoPlay,
            playerFactory: (uri, headers, type) {
              final p = _ResumeTestPlayer(uri);
              (players[item] ??= []).add(p);
              return p;
            },
          ),
        );
        await pool.setItems(['v8', 'v9']);
        await tester.pumpWidget(
          DefaultAssetBundle(
            bundle: _PosterAssetBundle(),
            child: MaterialApp(
              home: Scaffold(
                body: BrightonPrewarmFeedView<String>(
                  pool: pool,
                  fit: BoxFit.contain,
                  posterUrlBuilder: (_) => null,
                  posterAssetBuilder: (item) =>
                      item == 'v8' ? item8Asset : item9Asset,
                  snapshotCaptureOverride: (index) async =>
                      index == 0 ? v8Snap.clone() : null,
                  overlayBuilder: (_, _, _, _, _) => const SizedBox.shrink(),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));

        // Cache v8's snapshot via existing proactive capture so ambient colors
        // are derived from the same quality-check sample pixels.
        players['v8']!.first.emitPosition(const Duration(seconds: 3));
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(milliseconds: 200));
        await tester.runAsync(
          () => v8Snap.toByteData(format: ui.ImageByteFormat.rawRgba),
        );
        await tester.pump();

        final pageView = find.byType(PageView);
        final height = tester.getSize(pageView).height;
        final gesture = await tester.startGesture(tester.getCenter(pageView));
        await gesture.moveBy(Offset(0, -height * 0.45));
        await tester.pump(const Duration(milliseconds: 40));

        final ambient0 = find.byKey(
          const ValueKey('brighton-scroll-ambient-backdrop-0'),
        );
        final ambient1 = find.byKey(
          const ValueKey('brighton-scroll-ambient-backdrop-1'),
        );
        expect(ambient0, findsOneWidget);
        expect(ambient1, findsOneWidget);
        // iOS lightweight scroll backdrop must avoid full-screen ImageFiltered
        // blur and its Opacity layer on both snapshot-backed and fallback pages.
        expect(
          find.descendant(of: ambient0, matching: find.byType(ImageFiltered)),
          findsNothing,
        );
        expect(
          find.descendant(of: ambient0, matching: find.byType(Opacity)),
          findsNothing,
        );
        expect(
          find.descendant(of: ambient1, matching: find.byType(ImageFiltered)),
          findsNothing,
        );
        expect(
          find.descendant(of: ambient1, matching: find.byType(Opacity)),
          findsNothing,
        );

        final box0 = tester.widget<DecoratedBox>(
          find.descendant(of: ambient0, matching: find.byType(DecoratedBox)),
        );
        final box1 = tester.widget<DecoratedBox>(
          find.descendant(of: ambient1, matching: find.byType(DecoratedBox)),
        );
        final grad0 =
            (box0.decoration as BoxDecoration).gradient! as LinearGradient;
        final grad1 =
            (box1.decoration as BoxDecoration).gradient! as LinearGradient;
        // Page 0 uses snapshot-derived dimmed tint; page 1 (no snapshot) uses
        // the default dark fallback gradient.
        expect(grad0.colors, isNot(equals(grad1.colors)));
        expect(grad1.colors, const [Color(0xFF161922), Color(0xFF0C0E14)]);

        await gesture.moveBy(Offset(0, -height * 0.35));
        await gesture.up();
        await tester.pumpAndSettle();
        expect(pool.activeIndex, 1);
        expect(ambient0, findsNothing);
        expect(ambient1, findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => pool.close());
      },
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
    );

    testWidgets(
      'emits segmented perf events for swipeCommit and snapshotCapture',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final events = <BrightonFeedPerfEvent>[];
        final snap = await _prepareSnapshot(tester, const Color(0xFF38BDF8));
        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: 'https://cdn.example/$item.mp4',
            autoPlay: autoPlay,
            playerFactory: (uri, headers, type) {
              final p = _ResumeTestPlayer(uri);
              (players[item] ??= []).add(p);
              return p;
            },
          ),
        );
        await pool.setItems(['v6', 'v7']);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonPrewarmFeedView<String>(
                pool: pool,
                onPerfEvent: events.add,
                snapshotCaptureOverride: (_) async => snap.clone(),
                overlayBuilder: (_, _, _, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));
        players['v6']!.first.emitPosition(const Duration(seconds: 3));
        await tester.pump();

        // Drag 0 -> 1 triggers snapshotCapture + swipeCommit.
        final pageView = find.byType(PageView);
        final height = tester.getSize(pageView).height;
        final drag = await tester.startGesture(tester.getCenter(pageView));
        await drag.moveBy(Offset(0, -height * 0.75));
        await tester.pump();
        await drag.up();
        await tester.pumpAndSettle();
        await tester.runAsync(
          () => snap.toByteData(format: ui.ImageByteFormat.rawRgba),
        );
        await tester.pump();

        expect(
          events.where((e) => e.stage == BrightonFeedPerfStage.swipeCommit),
          isNotEmpty,
        );
        final snapEvents = events
            .where((e) => e.stage == BrightonFeedPerfStage.snapshotCapture)
            .toList();
        expect(snapEvents, isNotEmpty);
        expect(snapEvents.first.queryPosMs, isNotNull);
        expect(snapEvents.first.qualityReadMs, isNotNull);
        final snapLine = snapEvents.first.formatLogLine();
        expect(snapLine, contains('queryPosMs='));
        expect(snapLine, contains('qualityReadMs='));
        expect(snapLine, contains('trigger=outgoing'));
        for (final event in events) {
          expect(event.formatLogLine(), startsWith('[BrightonFeedPerf]'));
        }

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() => pool.close());
        snap.dispose();
      },
    );

    testWidgets(
      'retains snapshots across a 10-page 1->10->1 sweep under 2-decoder budget and holds item 1 snapshot until first frame ready',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final item1ReturnGate = Completer<void>();
        final items = List<String>.generate(10, (i) => 'v${i + 1}');
        final snaps = <ui.Image>[];
        for (var i = 0; i < 10; i++) {
          snaps.add(
            await _prepareSnapshot(
              tester,
              Color.fromARGB(255, 40 + i * 18, 120, 200),
            ),
          );
        }
        final pageController = PageController();
        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: 'https://cdn.example/$item.mp4',
            autoPlay: autoPlay,
            playerFactory: (uri, headers, type) {
              final list = players[item] ??= [];
              final p = _ResumeTestPlayer(
                uri,
                initGate: item == 'v1' && list.isNotEmpty
                    ? item1ReturnGate
                    : null,
              );
              list.add(p);
              return p;
            },
          ),
        );

        await pool.setItems(items);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonPrewarmFeedView<String>(
                pool: pool,
                pageController: pageController,
                posterUrlBuilder: (_) => null,
                snapshotCaptureOverride: (index) async => snaps[index].clone(),
                overlayBuilder: (_, _, _, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));

        // Sweep forward 1 -> 10, caching a snapshot on each visited item.
        for (var i = 0; i < 9; i++) {
          players[items[i]]!.last.emitPosition(const Duration(seconds: 2));
          await tester.pump(const Duration(milliseconds: 200));
          await tester.pump(const Duration(milliseconds: 200));
          await tester.runAsync(
            () => snaps[i].toByteData(format: ui.ImageByteFormat.rawRgba),
          );
          await tester.pump();
          pageController.jumpToPage(i + 1);
          await tester.pump(const Duration(milliseconds: 30));
        }
        expect(pool.activeIndex, 9);
        expect(pool.warmSlotCount, lessThanOrEqualTo(2));
        expect(pool.controllerAt(0), isNull);

        // Sweep back to item 1: item 1's snapshot must still be retained (not
        // evicted by a 5-slot cap) and held while decoder restores saved 2s.
        pageController.jumpToPage(0);
        await tester.pump(const Duration(milliseconds: 20));
        expect(pool.activeRestoreTargetPosition, const Duration(seconds: 2));
        final snapFinder = find.byKey(
          const ValueKey('brighton-resume-snapshot-0'),
        );
        expect(snapFinder, findsOneWidget);
        expect(
          tester.widget<RawImage>(snapFinder).image!.isCloneOf(snaps[0]),
          isTrue,
        );

        item1ReturnGate.complete();
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
        pageController.dispose();
        await tester.runAsync(() => pool.close());
        for (final s in snaps) {
          s.dispose();
        }
      },
    );

    testWidgets(
      'aligns saved resume target with fresh outgoing snapshot across drag drift and cuts immediately on verified return',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final frameSource = _FakeFrameSource();
        final digest = 'd' * 64;
        final snap146 = await _prepareSnapshot(tester, const Color(0xFF38BDF8));
        final pageController = PageController();
        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: 'https://cdn.example/$item.mp4',
            autoPlay: autoPlay,
            frameBinding: BrightonFrameBinding(
              source: frameSource,
              resourceDigest: digest,
            ),
            playerFactory: (uri, headers, type) {
              final p = _ResumeTestPlayer(uri);
              (players[item] ??= []).add(p);
              return p;
            },
          ),
        );
        await pool.setItems(['v6', 'v7']);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonPrewarmFeedView<String>(
                pool: pool,
                pageController: pageController,
                snapshotCaptureOverride: (index) async =>
                    index == 0 ? snap146.clone() : null,
                overlayBuilder: (_, _, _, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));

        // Play v6 to 1.46s and start dragging: fresh outgoing snapshot is
        // captured at 1.46s while the off-screen video drifts +420ms to 1.88s.
        players['v6']!.first.emitPosition(const Duration(milliseconds: 1460));
        await tester.pump();
        final pageView = find.byType(PageView);
        final height = tester.getSize(pageView).height;
        final drag = await tester.startGesture(tester.getCenter(pageView));
        await drag.moveBy(Offset(0, -height * 0.72));
        await tester.pump();
        await tester.runAsync(
          () => snap146.toByteData(format: ui.ImageByteFormat.rawRgba),
        );
        await tester.pump();
        players['v6']!.first.emitPosition(const Duration(milliseconds: 1880));
        await tester.pump();
        await drag.up();
        await tester.pumpAndSettle();

        // Saved resume target anchors to 1.46s (matching the visible snapshot)
        // instead of the off-screen drifted 1.88s fling position.
        expect(pool.activeIndex, 1);
        expect(pool.savedPositionAt(0), const Duration(milliseconds: 1460));

        // Returning to v6 cuts immediately (zero 160ms fade) once 1.46s renders.
        pageController.jumpToPage(0);
        await tester.pump(const Duration(milliseconds: 40));
        final snapFinder = find.byKey(
          const ValueKey('brighton-resume-snapshot-0'),
        );
        expect(snapFinder, findsOneWidget);
        expect(
          frameSource.emitAboutToRender(
            players['v6']!.last,
            pts: const Duration(milliseconds: 1460),
          ),
          isTrue,
        );
        await tester.idle();
        await tester.pump();
        await tester.pump();
        expect(snapFinder, findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        pageController.dispose();
        frameSource.dispose();
        await tester.runAsync(() => pool.close());
        snap146.dispose();
      },
    );

    testWidgets(
      'does not stamp an unrendered mid-seek intro surface as a mid-video snapshot and reveals when real mid frame arrives',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final frameSource = _FakeFrameSource();
        final digest = 'e' * 64;
        final introSnap = await _prepareSnapshot(
          tester,
          const Color(0xFF1E3A8A),
        );
        final midSnap = await _prepareSnapshot(tester, const Color(0xFFF59E0B));
        var captureCalls = 0;
        var useMidSnap = false;
        final pageController = PageController();
        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: 'https://cdn.example/$item.mp4',
            autoPlay: autoPlay,
            frameBinding: BrightonFrameBinding(
              source: frameSource,
              resourceDigest: digest,
            ),
            playerFactory: (uri, headers, type) {
              final p = _ResumeTestPlayer(uri);
              (players[item] ??= []).add(p);
              return p;
            },
          ),
        );
        await pool.setItems(['v8', 'v9']);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonPrewarmFeedView<String>(
                pool: pool,
                pageController: pageController,
                snapshotCaptureOverride: (index) async {
                  if (index != 0) return null;
                  captureCalls++;
                  return (useMidSnap ? midSnap : introSnap).clone();
                },
                overlayBuilder: (_, _, _, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));

        // Seek to 15s (mid-video) and leave before the 15s frame renders:
        // hasUnrenderedSeek must block poisoning the snapshot cache.
        await pool.activeController!.seekTo(const Duration(seconds: 15));
        expect(pool.activeController!.hasUnrenderedSeek, isTrue);
        final callsBeforeLeave = captureCalls;
        pageController.jumpToPage(1);
        await tester.pump(const Duration(milliseconds: 40));
        expect(captureCalls, callsBeforeLeave);
        expect(pool.savedPositionAt(0), const Duration(seconds: 15));

        // Return 9 -> 8: restores 15s and reveals cleanly once 15s renders.
        pageController.jumpToPage(0);
        await tester.pump(const Duration(milliseconds: 40));
        expect(pool.activeRestoreTargetPosition, const Duration(seconds: 15));
        expect(
          frameSource.emitAboutToRender(
            players['v8']!.last,
            pts: const Duration(seconds: 15),
          ),
          isTrue,
        );
        await tester.idle();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pumpAndSettle();
        expect(pool.activeRestoreTargetPosition, isNull);

        // Now play mid-video to 16s so hasUnrenderedSeek clears and midSnap is cached.
        useMidSnap = true;
        players['v8']!.last.emitPosition(const Duration(seconds: 16));
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(milliseconds: 200));
        await tester.runAsync(
          () => midSnap.toByteData(format: ui.ImageByteFormat.rawRgba),
        );
        await tester.pump();

        // Leave and return again: must show the real mid-video snapshot (not intro).
        pageController.jumpToPage(1);
        await tester.pump(const Duration(milliseconds: 30));
        pageController.jumpToPage(0);
        await tester.pump(const Duration(milliseconds: 20));
        final snapFinder = find.byKey(
          const ValueKey('brighton-resume-snapshot-0'),
        );
        expect(snapFinder, findsOneWidget);
        expect(
          tester.widget<RawImage>(snapFinder).image!.isCloneOf(midSnap),
          isTrue,
        );
        expect(
          tester.widget<RawImage>(snapFinder).image!.isCloneOf(introSnap),
          isFalse,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        pageController.dispose();
        frameSource.dispose();
        await tester.runAsync(() => pool.close());
        introSnap.dispose();
        midSnap.dispose();
      },
    );

    testWidgets(
      'keeps the snapshot paired with the native restore position across a late readback',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final snap1900 = await _prepareSnapshot(
          tester,
          const Color(0xFF38BDF8),
        );
        final laterSnapshot = await _prepareSnapshot(tester);
        final restoreGate = Completer<void>();
        final lateReadbackGate = Completer<void>();
        var item6Captures = 0;
        final pageController = PageController();
        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: 'https://cdn.example/$item.mp4',
            autoPlay: autoPlay,
            playerFactory: (uri, headers, type) {
              final list = players[item] ??= [];
              final p = _ResumeTestPlayer(
                uri,
                initGate: item == 'v6' && list.isNotEmpty ? restoreGate : null,
              );
              list.add(p);
              return p;
            },
          ),
        );
        await pool.setItems(['v6', 'v7']);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonPrewarmFeedView<String>(
                pool: pool,
                pageController: pageController,
                snapshotCaptureOverride: (index) async {
                  if (index != 0) return null;
                  if (++item6Captures == 1) return snap1900.clone();
                  await lateReadbackGate.future;
                  return laterSnapshot.clone();
                },
                overlayBuilder: (_, _, _, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));

        // Simulate video_player's 500ms polling lag: cached Dart position is
        // still 1.345s while native ExoPlayer has already rendered 1.900s.
        final p6 = players['v6']!.first;
        p6.emitPosition(const Duration(milliseconds: 1345));
        p6.exactNativePosition = const Duration(milliseconds: 1900);
        await tester.pump();

        final pageView = find.byType(PageView);
        final height = tester.getSize(pageView).height;
        final drag = await tester.startGesture(tester.getCenter(pageView));
        await drag.moveBy(Offset(0, -height * 0.72));
        await tester.pump();
        await tester.runAsync(
          () => snap1900.toByteData(format: ui.ImageByteFormat.rawRgba),
        );
        await tester.pump();
        await drag.up();
        await tester.pumpAndSettle();

        // Saved restore target must advance to the exact native 1.900s frame,
        // never rewinding back to the stale 1.345s Dart poll.
        expect(pool.activeIndex, 1);
        expect(pool.savedPositionAt(0), const Duration(milliseconds: 1900));

        lateReadbackGate.complete();
        await tester.pump();
        await tester.runAsync(
          () => laterSnapshot.toByteData(format: ui.ImageByteFormat.rawRgba),
        );
        await tester.pump();
        pageController.jumpToPage(0);
        await tester.pump(const Duration(milliseconds: 40));

        final snapshot = tester.widget<RawImage>(
          find.byKey(const ValueKey('brighton-resume-snapshot-0')),
        );
        expect(snapshot.image!.isCloneOf(snap1900), isTrue);
        expect(
          pool.activeRestoreTargetPosition,
          const Duration(milliseconds: 1900),
        );

        restoreGate.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        pageController.dispose();
        await tester.runAsync(() => pool.close());
        snap1900.dispose();
        laterSnapshot.dispose();
      },
    );

    testWidgets(
      'exposes honest waiting visual state and keeps renderedPosition anchored until mid-video frame arrives',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final frameSource = _FakeFrameSource();
        final digest = 'f' * 64;
        final perfEvents = <BrightonFeedPerfEvent>[];
        BrightonFeedPageVisualState? latestVisual;
        final pageController = PageController();
        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: 'https://cdn.example/$item.mp4',
            autoPlay: autoPlay,
            frameBinding: BrightonFrameBinding(
              source: frameSource,
              resourceDigest: digest,
            ),
            playerFactory: (uri, headers, type) {
              final p = _ResumeTestPlayer(uri);
              (players[item] ??= []).add(p);
              return p;
            },
          ),
        );
        await pool.setItems(['v8', 'v9']);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonPrewarmFeedView<String>(
                pool: pool,
                pageController: pageController,
                onPerfEvent: perfEvents.add,
                overlayBuilder: (context, item, index, controller, isActive) {
                  if (isActive && index == 0) {
                    latestVisual = BrightonFeedPageVisualState.maybeOf(context);
                  }
                  return const SizedBox.shrink();
                },
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));

        // 1) User scrubs to 15s while intro (0s) is on screen and frame hasn't
        // rendered yet: renderedPosition must stay at 0s (never claim 15s).
        await pool.activeController!.seekTo(const Duration(seconds: 15));
        await tester.pump();
        expect(pool.activeController!.hasUnrenderedSeek, isTrue);
        expect(pool.activeController!.position, const Duration(seconds: 15));
        expect(pool.activeController!.renderedPosition, Duration.zero);

        // 2) Leave v8 before 15s renders (no mid snapshot cached) and return:
        // visual state must report waiting WITHOUT matching snapshot.
        pageController.jumpToPage(1);
        await tester.pump(const Duration(milliseconds: 30));
        pageController.jumpToPage(0);
        await tester.pump(const Duration(milliseconds: 40));
        expect(latestVisual?.isWaitingForTargetFrame, isTrue);
        expect(latestVisual?.hasMatchingSnapshot, isFalse);
        expect(pool.activeController!.renderedPosition, Duration.zero);

        // 3) Real 15s frame arrives -> renderedPosition updates to 15s, waiting
        // clears, and firstFrameReveal logs nativeStartPos diagnostic field.
        expect(
          frameSource.emitAboutToRender(
            players['v8']!.last,
            pts: const Duration(seconds: 15),
          ),
          isTrue,
        );
        await tester.idle();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pumpAndSettle();
        expect(pool.activeController!.hasUnrenderedSeek, isFalse);
        expect(
          pool.activeController!.renderedPosition,
          const Duration(seconds: 15),
        );
        expect(latestVisual?.isWaitingForTargetFrame, isFalse);
        final revealEvent = perfEvents
            .where((e) => e.stage == BrightonFeedPerfStage.firstFrameReveal)
            .last;
        expect(revealEvent.formatLogLine(), contains('nativeStartPos='));

        await tester.pumpWidget(const SizedBox.shrink());
        pageController.dispose();
        frameSource.dispose();
        await tester.runAsync(() => pool.close());
      },
    );

    testWidgets(
      'does not lock a pre-loop-wrap snapshot as outgoingPositionOverride when a short clip wraps naturally before swipeCommit',
      (tester) async {
        final players = <String, List<_ResumeTestPlayer>>{};
        final preWrapSnap = await _prepareSnapshot(
          tester,
          const Color(0xFF38BDF8),
        );
        final postWrapSnap = await _prepareSnapshot(
          tester,
          const Color(0xFF22C55E),
        );
        var captureCount = 0;
        final pageController = PageController();
        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: 'https://cdn.example/$item.mp4',
            autoPlay: autoPlay,
            loop: true,
            playerFactory: (uri, headers, type) {
              final p = _ResumeTestPlayer(uri);
              (players[item] ??= []).add(p);
              return p;
            },
          ),
        );
        await pool.setItems(['v6', 'v7']);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: BrightonPrewarmFeedView<String>(
                pool: pool,
                pageController: pageController,
                snapshotCaptureOverride: (index) async {
                  if (index != 0) return null;
                  return (++captureCount == 1 ? preWrapSnap : postWrapSnap)
                      .clone();
                },
                overlayBuilder: (_, _, _, _, _) => const SizedBox.shrink(),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 40));

        // 1) Short clip plays near its end (7.10s) and caches a snapshot at 7.10s.
        final p6 = players['v6']!.first;
        p6.emitPosition(const Duration(milliseconds: 7100));
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump(const Duration(milliseconds: 200));
        await tester.runAsync(
          () => preWrapSnap.toByteData(format: ui.ImageByteFormat.rawRgba),
        );
        await tester.pump();
        expect(captureCount, 1);

        // 2) Short clip naturally loops back to 0.20s right before leaving page 0.
        p6.emitPosition(const Duration(milliseconds: 200));
        await tester.pump();

        // 3) Commit swipe 0 -> 1: saved position must stay at post-wrap 0.20s
        // (NOT locked to stale pre-wrap 7.10s) and fallback capture must run.
        pageController.jumpToPage(1);
        await tester.pump(const Duration(milliseconds: 40));
        expect(pool.activeIndex, 1);
        expect(pool.savedPositionAt(0), const Duration(milliseconds: 200));
        expect(captureCount, 2);

        await tester.pumpWidget(const SizedBox.shrink());
        pageController.dispose();
        await tester.runAsync(() => pool.close());
        preWrapSnap.dispose();
        postWrapSnap.dispose();
      },
    );
  });
}

class _FakeFrameSource implements BrightonFrameSource {
  final Map<Object, StreamController<BrightonOutputFrame>> _streams = {};
  final Map<Object, BrightonFrameRequest> _armed = {};

  @override
  Future<bool> arm(Object player, BrightonFrameRequest request) async {
    _armed[player] = request;
    return true;
  }

  @override
  Future<void> disarm(Object player, int throughTicket) async {
    _armed.remove(player);
  }

  @override
  Stream<BrightonOutputFrame> watch(Object player) => _streams
      .putIfAbsent(
        player,
        () => StreamController<BrightonOutputFrame>.broadcast(),
      )
      .stream;

  bool emitRenderedFirstFrame(VideoPlayerController player) {
    final request = _armed[player];
    final controller = _streams[player];
    if (request == null || controller == null || !controller.hasListener) {
      return false;
    }
    controller.add(
      BrightonOutputFrame(
        ticket: request.ticket,
        resourceDigest: request.resourceDigest,
        sessionId: request.sessionId,
        generation: request.generation,
        operationId: request.operationId,
        surfaceGeneration: request.surfaceGeneration,
        evidence: BrightonFrameEvidence.renderedFirstFrame,
        pts: null,
        nativeUptimeMs: 500,
        target: request.target,
      ),
    );
    return true;
  }

  bool emitAboutToRender(
    VideoPlayerController player, {
    required Duration pts,
  }) {
    final request = _armed[player];
    final controller = _streams[player];
    if (request == null || controller == null || !controller.hasListener) {
      return false;
    }
    controller.add(
      BrightonOutputFrame(
        ticket: request.ticket,
        resourceDigest: request.resourceDigest,
        sessionId: request.sessionId,
        generation: request.generation,
        operationId: request.operationId,
        surfaceGeneration: request.surfaceGeneration,
        evidence: BrightonFrameEvidence.aboutToRender,
        pts: pts,
        nativeUptimeMs: 520,
        target: request.target,
      ),
    );
    return true;
  }

  void dispose() {
    for (final s in _streams.values) {
      unawaited(s.close());
    }
    _streams.clear();
    _armed.clear();
  }
}

class _ResumeTestPlayer extends VideoPlayerController {
  _ResumeTestPlayer(super.dataSource, {this.initGate}) : super.networkUrl();

  final Completer<void>? initGate;
  Duration? exactNativePosition;

  @override
  Future<Duration?> get position async => exactNativePosition ?? value.position;

  @override
  Future<void> initialize() async {
    if (initGate != null) {
      await initGate!.future;
    }
    value = const VideoPlayerValue(
      duration: Duration(seconds: 30),
      isInitialized: true,
      size: Size(720, 1280),
    );
  }

  @override
  Future<void> setLooping(bool looping) async {
    value = value.copyWith(isLooping: looping);
  }

  @override
  Future<void> setVolume(double volume) async {
    value = value.copyWith(volume: volume);
  }

  @override
  Future<void> play() async {
    value = value.copyWith(isPlaying: true);
  }

  @override
  Future<void> pause() async {
    value = value.copyWith(isPlaying: false);
  }

  @override
  Future<void> seekTo(Duration position) async {
    value = value.copyWith(position: position);
  }

  @override
  Future<void> dispose() async {
    await super.dispose();
  }

  void emitPosition(Duration position) {
    value = value.copyWith(position: position);
  }
}
