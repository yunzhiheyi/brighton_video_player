import 'dart:async';
import 'dart:io';

import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart';

void main() {
  group('BrightonFeedPrewarmPool lifecycle, boundaries & L1 prefetch', () {
    test(
      'handles empty list, single item, and out-of-bounds index clamping',
      () async {
        final pool = BrightonFeedPrewarmPool<String>(
          controllerBuilder: (item, autoPlay) =>
              _StubFeedController(item, autoPlay: autoPlay),
        );

        await pool.setItems(const []);
        expect(pool.warmSlotCount, 0);
        expect(pool.activeController, isNull);
        pool.activate(5);
        expect(pool.warmSlotCount, 0);

        await pool.setItems(['only']);
        expect(pool.activeIndex, 0);
        expect(pool.warmSlotCount, 1);

        pool.activate(-3);
        expect(pool.activeIndex, 0);
        pool.activate(99);
        expect(pool.activeIndex, 0);

        await pool.close();
      },
    );

    test(
      'maintains bounded 3-slot window and evicts out-of-range slots',
      () async {
        final created = <String, _StubFeedController>{};
        final pool = BrightonFeedPrewarmPool<String>(
          controllerBuilder: (item, autoPlay) {
            final c = _StubFeedController(item, autoPlay: autoPlay);
            created[item] = c;
            return c;
          },
        );

        await pool.setItems(['v0', 'v1', 'v2', 'v3', 'v4']);
        expect(pool.warmSlotCount, 2);
        expect(pool.controllerAt(0)?.isPlayRequested, isTrue);
        expect(pool.controllerAt(1)?.isPlayRequested, isFalse);

        pool.activate(2);
        expect(pool.warmSlotCount, 3);
        expect(pool.controllerAt(0), isNull);
        expect(created['v0']?.closed, isTrue);
        expect(pool.controllerAt(2)?.isPlayRequested, isTrue);
        expect(pool.controllerAt(1)?.isPlayRequested, isFalse);
        expect(pool.controllerAt(3)?.isPlayRequested, isFalse);

        await pool.close();
      },
    );

    test(
      'propagates mute state across existing and newly warmed slots and retries cleanly',
      () async {
        final createdCount = <String, int>{};
        final pool = BrightonFeedPrewarmPool<String>(
          initialMuted: true,
          controllerBuilder: (item, autoPlay) {
            createdCount[item] = (createdCount[item] ?? 0) + 1;
            return _StubFeedController(item, autoPlay: autoPlay);
          },
        );

        await pool.setItems(['v0', 'v1', 'v2']);
        expect(pool.isMuted, isTrue);
        expect(pool.controllerAt(0)?.isMuted, isTrue);
        expect(pool.controllerAt(1)?.isMuted, isTrue);

        pool.toggleMute();
        expect(pool.isMuted, isFalse);
        expect(pool.controllerAt(0)?.isMuted, isFalse);
        expect(pool.controllerAt(1)?.isMuted, isFalse);

        pool.retry(0);
        expect(createdCount['v0'], 2);
        expect(pool.controllerAt(0)?.isPlayRequested, isTrue);

        await pool.close();
      },
    );

    test(
      'releases neighbor decoders on background and re-warms on resume',
      () async {
        final created = <String, _StubFeedController>{};
        final pool = BrightonFeedPrewarmPool<String>(
          releaseNeighborsOnBackground: true,
          controllerBuilder: (item, autoPlay) {
            final c = _StubFeedController(item, autoPlay: autoPlay);
            created[item] = c;
            return c;
          },
        );

        await pool.setItems(['v0', 'v1', 'v2'], initialIndex: 1);
        expect(pool.warmSlotCount, 3);

        pool.setForeground(false);
        expect(pool.warmSlotCount, 1);
        expect(pool.controllerAt(1), isNotNull);
        expect(pool.controllerAt(0), isNull);
        expect(pool.controllerAt(2), isNull);
        expect(created['v0']?.closed, isTrue);
        expect(created['v2']?.closed, isTrue);

        pool.setForeground(true);
        expect(pool.warmSlotCount, 3);
        expect(pool.controllerAt(0), isNotNull);
        expect(pool.controllerAt(1), isNotNull);
        expect(pool.controllerAt(2), isNotNull);

        await pool.close();
      },
    );

    test(
      'trimMemory evicts neighbors in foreground and active slot in background',
      () async {
        final pool = BrightonFeedPrewarmPool<String>(
          releaseNeighborsOnBackground: false,
          controllerBuilder: (item, autoPlay) =>
              _StubFeedController(item, autoPlay: autoPlay),
        );

        await pool.setItems(['v0', 'v1', 'v2'], initialIndex: 1);
        expect(pool.warmSlotCount, 3);

        pool.trimMemory(evictActiveWhenBackground: true);
        expect(pool.isMemoryDegraded, isTrue);
        expect(pool.memoryTrimCount, 1);
        expect(pool.warmSlotCount, 1);
        expect(pool.controllerAt(1), isNotNull);

        pool.setForeground(false);
        pool.trimMemory(evictActiveWhenBackground: true);
        expect(pool.warmSlotCount, 0);
        expect(pool.memoryTrimCount, 2);

        pool.setForeground(true);
        expect(pool.isMemoryDegraded, isFalse);
        expect(pool.warmSlotCount, 3);
        expect(pool.controllerAt(1), isNotNull);

        await pool.close();
      },
    );

    test(
      'prefetches L1 window sequentially after active init and skips already prefetched items',
      () async {
        final activeInitGate = Completer<void>();
        final prefetchedOrder = <String>[];

        final pool = BrightonFeedPrewarmPool<String>(
          dataPrefetchAhead: 3,
          dataPrefetchDelay: const Duration(milliseconds: 10),
          controllerBuilder: (item, autoPlay) => _StubFeedController(
            item,
            autoPlay: autoPlay,
            initGate: item == 'v0' ? activeInitGate : null,
          ),
          dataPrefetcher: (item, token) async {
            prefetchedOrder.add(item);
          },
        );

        await pool.setItems(['v0', 'v1', 'v2', 'v3', 'v4']);
        await Future<void>.delayed(const Duration(milliseconds: 35));
        // Active page has not finished initializing yet: L1 prefetch must yield.
        expect(prefetchedOrder, isEmpty);

        activeInitGate.complete();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(prefetchedOrder, ['v1', 'v2', 'v3']);
        expect(pool.prefetchedIndices, {1, 2, 3});

        // Swiping forward by 1 only prefetches the new tail item (v4).
        pool.activate(1);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(prefetchedOrder, ['v1', 'v2', 'v3', 'v4']);
        expect(pool.prefetchedIndices, {1, 2, 3, 4});

        await pool.close();
      },
    );

    test('cancels in-flight L1 prefetch immediately on page swipe', () async {
      final cancelledItems = <String>[];
      final startedItems = <String>[];
      final firstPrefetchGate = Completer<void>();

      final pool = BrightonFeedPrewarmPool<String>(
        dataPrefetchAhead: 3,
        dataPrefetchDelay: const Duration(milliseconds: 10),
        controllerBuilder: (item, autoPlay) =>
            _StubFeedController(item, autoPlay: autoPlay),
        dataPrefetcher: (item, token) async {
          startedItems.add(item);
          token.onCancel(() => cancelledItems.add(item));
          if (item == 'v1') {
            await firstPrefetchGate.future;
          }
        },
      );

      await pool.setItems(['v0', 'v1', 'v2', 'v3', 'v4']);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(startedItems, contains('v1'));

      pool.activate(1);
      expect(cancelledItems, contains('v1'));

      if (!firstPrefetchGate.isCompleted) firstPrefetchGate.complete();
      await pool.close();
    });

    test(
      'progress-only ticks do not trigger pool listeners while presentation transitions do',
      () async {
        final players = <String, _FakeProgressPlayer>{};
        final pool = BrightonFeedPrewarmPool<String>(
          preloadAhead: 0,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: 'https://cdn.example/$item.mp4',
            autoPlay: autoPlay,
            playerFactory: (uri, headers, type) =>
                players[item] = _FakeProgressPlayer(uri),
          ),
        );

        await pool.setItems(['v0']);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        final player = players['v0']!;
        final controller = pool.activeController!;
        expect(controller.isInitialized, isTrue);

        var poolNotifications = 0;
        pool.addListener(() => poolNotifications++);

        // Progress-only ticks (including initial position advance) must not spam pool listeners.
        player.emitPosition(const Duration(milliseconds: 500));
        await Future<void>.delayed(const Duration(milliseconds: 170));
        player.emitPosition(const Duration(milliseconds: 700));
        await Future<void>.delayed(const Duration(milliseconds: 170));
        player.emitPosition(const Duration(milliseconds: 900));
        expect(poolNotifications, 0);

        // Presentation state change (e.g. pause/volume) notifies pool immediately.
        await controller.setVolume(0.5);
        expect(poolNotifications, greaterThan(0));

        await pool.close();
      },
    );

    test(
      'resumes playback after immediate background/foreground before first frame initializes',
      () async {
        final v6InitGate = Completer<void>();
        final v7CloseGate = Completer<void>();
        final pool = BrightonFeedPrewarmPool<String>(
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) => _StubFeedController(
            item,
            autoPlay: autoPlay,
            initGate: item == 'v6' ? v6InitGate : null,
            closeGate: item == 'v7' ? v7CloseGate : null,
          ),
        );

        await pool.setItems(['v0', 'v1', 'v2', 'v3', 'v4', 'v5', 'v6', 'v7']);
        pool.activate(7);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(pool.activeController?.isPlaying, isTrue);

        // Reverse swipe 8 -> 7 (indices 7 -> 6) and immediately press Home
        // before v6 finishes releasing v7 or initializing its first frame.
        pool.activate(6);
        final v6 = pool.activeController! as _StubFeedController;
        expect(v6.isInitialized, isFalse);
        expect(v6.isPlaying, isFalse);
        expect(v6.isPlayRequested, isTrue);

        pool.setForeground(false);
        expect(v6.isPlayRequested, isFalse);

        // Old slot finishes closing while backgrounded, then user returns.
        v7CloseGate.complete();
        await Future<void>.delayed(const Duration(milliseconds: 20));

        pool.setForeground(true);
        v6InitGate.complete();
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(pool.activeIndex, 6);
        expect(pool.activeController?.isInitialized, isTrue);
        expect(pool.activeController?.isPlayRequested, isTrue);
        expect(pool.activeController?.isPlaying, isTrue);

        await pool.close();
      },
    );

    test(
      'keeps manual pause paused across background/foreground and background trimMemory',
      () async {
        final pool = BrightonFeedPrewarmPool<String>(
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) =>
              _StubFeedController(item, autoPlay: autoPlay),
        );

        await pool.setItems(['v0', 'v1', 'v2']);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(pool.activeController?.isPlaying, isTrue);

        // User manually pauses before backgrounding.
        await pool.activeController!.pause();
        expect(pool.activeController?.isPlayRequested, isFalse);
        expect(pool.activeController?.isPlaying, isFalse);

        pool.setForeground(false);
        pool.setForeground(true);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(pool.activeController?.isPlayRequested, isFalse);
        expect(pool.activeController?.isPlaying, isFalse);

        // Even if OS trims active slot in background, manual pause is preserved.
        pool.setForeground(false);
        pool.trimMemory(evictActiveWhenBackground: true);
        expect(pool.warmSlotCount, 0);

        pool.setForeground(true);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(pool.activeController?.isInitialized, isTrue);
        expect(pool.activeController?.isPlayRequested, isFalse);
        expect(pool.activeController?.isPlaying, isFalse);

        await pool.close();
      },
    );

    test(
      'preserves auto-play intent across background trimMemory eviction before first frame',
      () async {
        final firstInitGate = Completer<void>();
        var createdV0 = 0;
        final pool = BrightonFeedPrewarmPool<String>(
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) {
            if (item == 'v0') {
              createdV0++;
              return _StubFeedController(
                item,
                autoPlay: autoPlay,
                initGate: createdV0 == 1 ? firstInitGate : null,
              );
            }
            return _StubFeedController(item, autoPlay: autoPlay);
          },
        );

        await pool.setItems(['v0', 'v1']);
        expect(pool.activeController?.isInitialized, isFalse);
        expect(pool.activeController?.isPlayRequested, isTrue);

        pool.setForeground(false);
        pool.trimMemory(evictActiveWhenBackground: true);
        expect(pool.warmSlotCount, 0);

        pool.setForeground(true);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(createdV0, 2);
        expect(pool.activeController?.isInitialized, isTrue);
        expect(pool.activeController?.isPlayRequested, isTrue);
        expect(pool.activeController?.isPlaying, isTrue);

        if (!firstInitGate.isCompleted) firstInitGate.complete();
        await pool.close();
      },
    );

    test(
      'promotes delayed prewarm neighbor to active on rapid swipe without dropping initialize',
      () async {
        final v0InitGate = Completer<void>();
        final created = <String, _StubFeedController>{};
        final pool = BrightonFeedPrewarmPool<String>(
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (item, autoPlay) {
            final c = _StubFeedController(
              item,
              autoPlay: autoPlay,
              initGate: item == 'v0' ? v0InitGate : null,
            );
            created[item] = c;
            return c;
          },
        );

        await pool.setItems(['v0', 'v1', 'v2']);
        // v1 was created as a neighbor waiting behind v0's activeReadyGate.
        final v1 = created['v1']!;
        expect(v1.initializeCalls, 0);

        // Rapidly swipe to v1 while v0 has not finished initializing yet.
        pool.activate(1);
        await Future<void>.delayed(const Duration(milliseconds: 30));

        expect(pool.activeIndex, 1);
        expect(v1.initializeCalls, greaterThanOrEqualTo(1));
        expect(v1.isInitialized, isTrue);
        expect(v1.isPlayRequested, isTrue);
        expect(v1.isPlaying, isTrue);

        if (!v0InitGate.isCompleted) v0InitGate.complete();
        await pool.close();
      },
    );

    test(
      'restores scrubbed position while staying paused across background trimMemory recreation',
      () async {
        final players = <String, List<_FakeProgressPlayer>>{};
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
              final player = _FakeProgressPlayer(uri);
              (players[item] ??= []).add(player);
              return player;
            },
          ),
        );

        await pool.setItems(['v0', 'v1', 'v2']);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final first = pool.activeController!;
        expect(first.isPlaying, isTrue);

        // Manually pause and scrub to 13s (~43% of 30s).
        await first.pause();
        await first.seekTo(const Duration(seconds: 13));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(first.isPlayRequested, isFalse);
        expect(first.isPlaying, isFalse);
        expect(first.position, const Duration(seconds: 13));

        // Background + OS trimMemory evicts active slot.
        pool.setForeground(false);
        pool.trimMemory(evictActiveWhenBackground: true);
        expect(pool.warmSlotCount, 0);

        // Foreground return recreates active slot paused at 13s.
        pool.setForeground(true);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        final restored = pool.activeController!;
        expect(pool.activeIndex, 0);
        expect(restored.isInitialized, isTrue);
        expect(restored.isPlayRequested, isFalse);
        expect(restored.isPlaying, isFalse);
        expect(restored.position, const Duration(seconds: 13));
        expect(players['v0']!.length, 2);

        await pool.close();
      },
    );

    test(
      'restores playing position and resumes playback across background trimMemory recreation',
      () async {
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
            playerFactory: (uri, headers, type) => _FakeProgressPlayer(uri),
          ),
        );

        await pool.setItems(['v0', 'v1']);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final first = pool.activeController!;
        await first.seekTo(const Duration(seconds: 15));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(first.isPlayRequested, isTrue);
        expect(first.isPlaying, isTrue);
        expect(first.position, const Duration(seconds: 15));

        pool.setForeground(false);
        pool.trimMemory(evictActiveWhenBackground: true);
        expect(pool.warmSlotCount, 0);

        pool.setForeground(true);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        final restored = pool.activeController!;
        expect(restored.isInitialized, isTrue);
        expect(restored.isPlayRequested, isTrue);
        expect(restored.isPlaying, isTrue);
        expect(restored.position, const Duration(seconds: 15));

        await pool.close();
      },
    );

    test(
      'preserves scrubbed paused position across proxy recoverAfterResume on foreground return',
      () async {
        final adapter = _FakeRecoverableProxyAdapter();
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
            playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
            cacheAdapter: adapter,
            playerFactory: (uri, headers, type) => _FakeProgressPlayer(uri),
          ),
        );

        await pool.setItems(['v0']);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final active = pool.activeController!;
        expect(active.isUsingLocalProxy, isTrue);

        await active.pause();
        await active.seekTo(const Duration(seconds: 14));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(active.position, const Duration(seconds: 14));
        expect(active.isPlayRequested, isFalse);

        // Simulate backgrounding where the OS stopped the loopback proxy.
        pool.setForeground(false);
        adapter.needsRestart = true;

        pool.setForeground(true);
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(adapter.recoverCalls, 1);
        expect(active.isInitialized, isTrue);
        expect(active.isPlayRequested, isFalse);
        expect(active.isPlaying, isFalse);
        expect(active.position, const Duration(seconds: 14));

        await pool.close();
      },
    );

    test(
      'recovers errored active paused slot without losing position and clears saved position on swipe',
      () async {
        final players = <String, List<_FakeProgressPlayer>>{};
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
              final player = _FakeProgressPlayer(uri);
              (players[item] ??= []).add(player);
              return player;
            },
          ),
        );

        await pool.setItems(['v0', 'v1']);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final first = pool.activeController!;
        await first.pause();
        await first.seekTo(const Duration(seconds: 12));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(first.position, const Duration(seconds: 12));

        // Backgrounding captures 12s; simulate native decoder error while paused.
        pool.setForeground(false);
        players['v0']!.last.emitError('Codec surface lost');
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(first.hasError, isTrue);

        // Foreground return recreates active slot, stays paused, and restores 12s.
        pool.setForeground(true);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        final recovered = pool.activeController!;
        expect(recovered.hasError, isFalse);
        expect(recovered.isInitialized, isTrue);
        expect(recovered.isPlayRequested, isFalse);
        expect(recovered.isPlaying, isFalse);
        expect(recovered.position, const Duration(seconds: 12));

        // Swiping to next item must not inherit v0's saved position.
        pool.activate(1);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(pool.activeIndex, 1);
        expect(pool.activeController?.position, Duration.zero);

        await pool.close();
      },
    );

    test(
      'exposes foreground recovery state and pending restore position/duration until ready',
      () async {
        final secondInitGate = Completer<void>();
        var createdCount = 0;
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
              createdCount++;
              return _FakeProgressPlayer(
                uri,
                initGate: createdCount == 2 ? secondInitGate : null,
              );
            },
          ),
        );

        await pool.setItems(['v0']);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final first = pool.activeController!;
        await first.pause();
        await first.seekTo(const Duration(seconds: 13));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(pool.isRecoveringFromBackground, isFalse);

        pool.setForeground(false);
        pool.trimMemory(evictActiveWhenBackground: true);
        pool.setForeground(true);

        // While active slot is rebuilding, recovery flag and saved seekbar anchor are exposed.
        expect(pool.isRecoveringFromBackground, isTrue);
        expect(pool.pendingRestorePosition, const Duration(seconds: 13));
        expect(pool.pendingRestoreDuration, const Duration(seconds: 30));

        secondInitGate.complete();
        await Future<void>.delayed(const Duration(milliseconds: 40));

        expect(pool.isRecoveringFromBackground, isFalse);
        expect(pool.pendingRestorePosition, isNull);
        expect(pool.activeController?.position, const Duration(seconds: 13));
        expect(pool.activeController?.isPlayRequested, isFalse);

        await pool.close();
      },
    );

    test(
      'keeps healthy cold slow-origin proxy within initializationTimeout while falling back on hung or errored proxy with reason classification',
      () async {
        // 1. Healthy cold slow origin: exceeds proxyTimeout (40ms) but advances
        // bytes across slices and completes within initializationTimeout (400ms).
        var progressingTicks = 0;
        final slowHealthyAdapter = _FakeRecoverableProxyAdapter()
          ..activeUpstream = true
          ..upstreamBytesProvider = () => (++progressingTicks) * 131072;
        final slowController = BrightonVideoController(
          sourceUrl: Uri(
            scheme: 'https',
            host: 'cdn.example',
            path: '/leedon-green.mp4',
          ).toString(),
          mediaId: 'leedon-green',
          playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
          cacheAdapter: slowHealthyAdapter,
          proxyTimeout: const Duration(milliseconds: 40),
          initializationTimeout: const Duration(milliseconds: 400),
          playerFactory: (uri, headers, type) => _FakeProgressPlayer(
            uri,
            initDelay: const Duration(milliseconds: 110),
          ),
        );
        await slowController.initialize();
        expect(slowController.isInitialized, isTrue);
        expect(slowController.isUsingLocalProxy, isTrue);
        expect(slowController.metrics.fallbackCount, 0);
        expect(slowController.metrics.lastFallbackReason, isNull);
        await slowController.close();

        // 1b. Stalled upstream (activeUpstream=true, 0 byte progress): falls back
        // after one extra slice (~80ms), well before initializationTimeout (400ms).
        final stalledAdapter = _FakeRecoverableProxyAdapter()
          ..activeUpstream = true
          ..upstreamBytes = 0;
        final sw = Stopwatch()..start();
        final stalledController = BrightonVideoController(
          sourceUrl: Uri(
            scheme: 'https',
            host: 'cdn.example',
            path: '/stalled-origin.mp4',
          ).toString(),
          mediaId: 'stalled-origin',
          playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
          cacheAdapter: stalledAdapter,
          proxyTimeout: const Duration(milliseconds: 40),
          initializationTimeout: const Duration(milliseconds: 400),
          playerFactory: (uri, headers, type) => _FakeProgressPlayer(
            uri,
            initDelay: uri.host == '127.0.0.1'
                ? const Duration(milliseconds: 350)
                : Duration.zero,
          ),
        );
        await stalledController.initialize();
        sw.stop();
        expect(stalledController.isInitialized, isTrue);
        expect(stalledController.isUsingLocalProxy, isFalse);
        expect(
          stalledController.metrics.lastFallbackReason,
          BrightonFallbackReason.proxyInitTimeout,
        );
        expect(sw.elapsedMilliseconds, lessThan(260));
        await stalledController.close();

        // 2. Hung proxy (no active upstream): falls back at proxyTimeout with
        // proxyInitTimeout and sample mediaId.
        final hungAdapter = _FakeRecoverableProxyAdapter()
          ..activeUpstream = false;
        final hungEvents = <BrightonPlaybackEvent>[];
        final hungController = BrightonVideoController(
          sourceUrl: Uri(
            scheme: 'https',
            host: 'cdn.example',
            path: '/leedon-green.mp4',
          ).toString(),
          mediaId: 'leedon-green',
          playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
          cacheAdapter: hungAdapter,
          proxyTimeout: const Duration(milliseconds: 40),
          initializationTimeout: const Duration(milliseconds: 400),
          playerFactory: (uri, headers, type) => _FakeProgressPlayer(
            uri,
            initDelay: uri.host == '127.0.0.1'
                ? const Duration(milliseconds: 200)
                : Duration.zero,
          ),
        );
        final sub = hungController.events.listen(hungEvents.add);
        await hungController.initialize();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(hungController.isInitialized, isTrue);
        expect(hungController.isUsingLocalProxy, isFalse);
        expect(hungController.metrics.fallbackCount, 1);
        expect(
          hungController.metrics.lastFallbackReason,
          BrightonFallbackReason.proxyInitTimeout,
        );
        final fbEvent = hungEvents.firstWhere(
          (e) => e.type == BrightonPlaybackEventType.fallbackStarted,
        );
        expect(fbEvent.fallbackReason, BrightonFallbackReason.proxyInitTimeout);
        expect(fbEvent.mediaId, 'leedon-green');
        await sub.cancel();
        await hungController.close();

        // 3. HTTP 502 error from proxy -> proxyHttpStatus.
        final httpController = BrightonVideoController(
          sourceUrl: Uri(
            scheme: 'https',
            host: 'cdn.example',
            path: '/sample-http.mp4',
          ).toString(),
          customCacheId: 'sample-http',
          playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
          cacheAdapter: _FakeRecoverableProxyAdapter(),
          playerFactory: (uri, headers, type) => _FakeProgressPlayer(
            uri,
            initError: uri.host == '127.0.0.1'
                ? StateError('Invalid response code: 502')
                : null,
          ),
        );
        await httpController.initialize();
        expect(httpController.isUsingLocalProxy, isFalse);
        expect(
          httpController.metrics.lastFallbackReason,
          BrightonFallbackReason.proxyHttpStatus,
        );
        await httpController.close();

        // 4. Player parse/codec error -> playerParseOrDecode.
        final parseController = BrightonVideoController(
          sourceUrl: Uri(
            scheme: 'https',
            host: 'cdn.example',
            path: '/sample-parse.mp4',
          ).toString(),
          customCacheId: 'sample-parse',
          playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
          cacheAdapter: _FakeRecoverableProxyAdapter(),
          playerFactory: (uri, headers, type) => _FakeProgressPlayer(
            uri,
            initError: uri.host == '127.0.0.1'
                ? StateError('MediaCodec decoder extractor format error')
                : null,
          ),
        );
        await parseController.initialize();
        expect(parseController.isUsingLocalProxy, isFalse);
        expect(
          parseController.metrics.lastFallbackReason,
          BrightonFallbackReason.playerParseOrDecode,
        );
        await parseController.close();

        // 5. Immediate resolve error (non-timeout) -> proxyResolveError (not timeout).
        final resolveErrController = BrightonVideoController(
          sourceUrl: Uri(
            scheme: 'https',
            host: 'cdn.example',
            path: '/sample-resolve-err.mp4',
          ).toString(),
          mediaId: 'sample-resolve-err',
          playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
          cacheAdapter: _FakeRecoverableProxyAdapter()
            ..resolveError = ArgumentError('header mismatch'),
          playerFactory: (uri, headers, type) => _FakeProgressPlayer(uri),
        );
        await resolveErrController.initialize();
        expect(resolveErrController.isUsingLocalProxy, isFalse);
        expect(
          resolveErrController.metrics.lastFallbackReason,
          BrightonFallbackReason.proxyResolveError,
        );
        await resolveErrController.close();
      },
    );

    test(
      'RangeVideoCacheAdapter with empty source headers and non-empty diagnostic mediaId stays on PROXY without cache error',
      () async {
        final loader = Mp4RangeLoader(transport: _NoopRangeTransport());
        final proxy = Mp4LoopbackProxy(loader);
        final uri = Uri(
          scheme: 'https',
          host: 'cdn.example',
          path: '/leedon-green.mp4',
        );
        final source = MediaSource(
          uri: uri,
          key: ResourceKey(
            tenant: 'demo',
            permissionScope: 'public-demo',
            contentId: 'leedon-green',
            assetVersion: '1',
          ),
        );
        final controller = BrightonVideoController(
          sourceUrl: uri.toString(),
          mediaId: 'leedon-green',
          playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
          cacheAdapter: RangeVideoCacheAdapter(
            source: source,
            loader: loader,
            proxy: proxy,
          ),
          playerFactory: (playUri, headers, type) =>
              _FakeProgressPlayer(playUri),
        );
        final events = <BrightonPlaybackEvent>[];
        final sub = controller.events.listen(events.add);

        await controller.initialize();
        await controller.refreshCacheState();
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(controller.isInitialized, isTrue);
        expect(controller.isUsingLocalProxy, isTrue);
        expect(controller.metrics.fallbackCount, 0);
        expect(controller.metrics.lastFallbackReason, isNull);
        expect(controller.cacheState, isNot(BrightonVideoCacheState.error));
        expect(
          events.any(
            (e) =>
                e.type == BrightonPlaybackEventType.nativeReady &&
                e.mediaId == 'leedon-green',
          ),
          isTrue,
        );

        await sub.cancel();
        await controller.close();
        await proxy.close();
        await loader.close();
      },
    );

    test(
      'RangeLoadTraceLog records bounded privacy-safe milestones without URLs or tokens',
      () async {
        final controller = StreamController<RangeLoadEvent>.broadcast();
        final emitted = <String>[];
        final trace = RangeLoadTraceLog(
          controller.stream,
          maxEntries: 2,
          labelForDigest: (d) => d == 'digest-p8' ? 'leedon-green' : d,
          onLine: emitted.add,
        );
        controller.add(
          RangeLoadEvent(
            type: RangeLoadEventType.requestStarted,
            elapsed: const Duration(milliseconds: 12),
            resourceDigest: 'digest-p8',
            range: ByteRange(0, 1048576),
            priority: RangePriority.playback,
            requestId: 1,
          ),
        );
        controller.add(
          RangeLoadEvent(
            type: RangeLoadEventType.upstreamBytes,
            elapsed: const Duration(milliseconds: 15),
            resourceDigest: 'digest-p8',
            range: ByteRange(0, 1048576),
            bytes: 16384,
            requestId: 1,
          ),
        );
        controller.add(
          RangeLoadEvent(
            type: RangeLoadEventType.headersReceived,
            elapsed: const Duration(milliseconds: 50),
            resourceDigest: 'digest-p8',
            range: ByteRange(0, 1048576),
            requestId: 1,
          ),
        );
        controller.add(
          RangeLoadEvent(
            type: RangeLoadEventType.completed,
            elapsed: const Duration(milliseconds: 90),
            resourceDigest: 'digest-p8',
            range: ByteRange(0, 1048576),
            bytes: 1048576,
            requestId: 1,
          ),
        );
        await Future<void>.delayed(Duration.zero);
        // upstreamBytes is filtered out; maxEntries=2 retains the latest 2 lines.
        expect(emitted.length, 3);
        expect(trace.entries.length, 2);
        expect(trace.entries.last, contains('item=leedon-green'));
        expect(trace.entries.last, contains('0..1048575'));
        expect(trace.entries.last, contains('completed'));
        expect(trace.entries.last, isNot(contains('http')));
        await trace.close();
        await controller.close();
      },
    );

    test(
      'records outgoing item progress before eviction and restores on 7->8->7 for both recreated and prewarmed slots',
      () async {
        // 1. Android 2-slot budget (preloadBehind: 0): leaving v7 evicts it,
        // returning v8->v7 recreates v7 and seeks to saved 15s + auto-plays.
        final players = <String, List<_FakeProgressPlayer>>{};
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
            playerFactory: (uri, headers, type) {
              final p = _FakeProgressPlayer(uri);
              (players[item] ??= []).add(p);
              return p;
            },
          ),
        );

        await pool.setItems(['v7', 'v8', 'v9']);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        // First-time entry starts from 0:00.
        expect(pool.savedPositionAt(0), isNull);
        expect(pool.activeController?.position, Duration.zero);

        await pool.activeController!.seekTo(const Duration(seconds: 15));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(pool.activeController?.position, const Duration(seconds: 15));

        // 7 -> 8: records v7 at 15s before pausing/evicting v7.
        pool.activate(1);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(pool.controllerAt(0), isNull);
        expect(pool.savedPositionAt(0), const Duration(seconds: 15));
        // First-time entry to v8 starts from 0:00.
        expect(pool.activeController?.position, Duration.zero);

        // 8 -> 7: recreates v7, restores 15s, and auto-plays.
        pool.activate(0);
        expect(pool.activeRestoreTargetPosition, const Duration(seconds: 15));
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(pool.activeIndex, 0);
        expect(pool.activeController?.isInitialized, isTrue);
        expect(pool.activeController?.isPlayRequested, isTrue);
        expect(pool.activeController?.isPlaying, isTrue);
        expect(pool.activeController?.position, const Duration(seconds: 15));
        expect(players['v7']!.length, 2);

        // Fast 8 -> 7 followed immediately by background + trimMemory + foreground
        // still restores v7 to 15s and auto-plays.
        pool.activate(1);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        pool.activate(0);
        pool.setForeground(false);
        pool.trimMemory(evictActiveWhenBackground: true);
        pool.setForeground(true);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(pool.activeIndex, 0);
        expect(pool.activeController?.isPlayRequested, isTrue);
        expect(pool.activeController?.isPlaying, isTrue);
        expect(pool.activeController?.position, const Duration(seconds: 15));

        // setItems resets feed lifecycle and clears saved positions.
        await pool.setItems(['v7', 'v8']);
        expect(pool.savedPositionAt(0), isNull);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(pool.activeController?.position, Duration.zero);
        await pool.close();

        // 2. Reused prewarmed slot (preloadBehind: 1 where neighbor was warmed at 0:00):
        // returning seeks the reused controller to the saved position before playing.
        final reusedPlayers = <String, List<_FakeProgressPlayer>>{};
        final reusePool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 1,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: Uri(
              scheme: 'https',
              host: 'cdn.example',
              path: '/$item.mp4',
            ).toString(),
            autoPlay: autoPlay,
            playerFactory: (uri, headers, type) {
              final p = _FakeProgressPlayer(uri);
              (reusedPlayers[item] ??= []).add(p);
              return p;
            },
          ),
        );

        await reusePool.setItems(['v7', 'v8', 'v9']);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await reusePool.activeController!.seekTo(const Duration(seconds: 14));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        // Move to v9 so v7 is evicted, then move to v8 (warms v7 at 0:00), then return to v7.
        reusePool.activate(2);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(reusePool.controllerAt(0), isNull);
        reusePool.activate(1);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        final prewarmedV7 = reusePool.controllerAt(0)!;
        expect(prewarmedV7.isInitialized, isTrue);
        expect(prewarmedV7.position, Duration.zero);

        reusePool.activate(0);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(identical(reusePool.activeController, prewarmedV7), isTrue);
        expect(prewarmedV7.isPlayRequested, isTrue);
        expect(prewarmedV7.position, const Duration(seconds: 14));
        await reusePool.close();
      },
    );

    test(
      'paused neighbor streaming on shared Mp4RangeLoader(maxConcurrent: 2) yields immediately to returning active item without breaking its own stream',
      () async {
        final transport = _ControllableRangeTransport();
        final loader = Mp4RangeLoader(
          transport: transport,
          maxConcurrent: 2,
          maxRangeBytes: 4,
        );
        final proxy = Mp4LoopbackProxy(loader);
        final item7Uri = Uri(
          scheme: 'https',
          host: 'cdn.example',
          path: '/item7.mp4',
        );
        final item8Uri = Uri(
          scheme: 'https',
          host: 'cdn.example',
          path: '/item8.mp4',
        );
        final item7Source = MediaSource(
          uri: item7Uri,
          key: ResourceKey(
            tenant: 'demo',
            permissionScope: 'public',
            contentId: 'item7',
            assetVersion: '1',
          ),
        );
        final item8Source = MediaSource(
          uri: item8Uri,
          key: ResourceKey(
            tenant: 'demo',
            permissionScope: 'public',
            contentId: 'item8',
            assetVersion: '1',
          ),
        );
        transport.registerPayload(item7Source.key, [
          10,
          11,
          12,
          13,
          14,
          15,
          16,
          17,
        ]);
        transport.registerPayload(item8Source.key, [
          20,
          21,
          22,
          23,
          24,
          25,
          26,
          27,
          28,
          29,
          30,
          31,
        ]);

        final sources = [item7Source, item8Source];
        final pool = BrightonFeedPrewarmPool<MediaSource>(
          itemKeyBuilder: (s) => s.key.contentId,
          preloadAhead: 1,
          preloadBehind: 0,
          controllerBuilder: (source, autoPlay) => BrightonVideoController(
            sourceUrl: source.uri.toString(),
            autoPlay: autoPlay,
            playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
            cacheAdapter: RangeVideoCacheAdapter(
              source: source,
              loader: loader,
              proxy: proxy,
            ),
            playerFactory: (uri, headers, type) => _FakeProgressPlayer(uri),
          ),
        );

        await pool.setItems(sources, initialIndex: 1);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(loader.isActiveResource(item8Source.key), isTrue);
        expect(loader.isActiveResource(item7Source.key), isFalse);

        // Stall item8's chunk 0 mid-body and hold chunk 1 lookahead so item8
        // occupies 2/2 concurrent slots in Mp4RangeLoader.
        transport.holdAfterFirstChunkFor(item8Source.key);
        final item8Read = await ProgressiveRead.open(loader, item8Source);
        final item8Bytes = <int>[];
        final item8Done = Completer<void>();
        final sub = item8Read.stream.listen(
          item8Bytes.addAll,
          onDone: () {
            if (!item8Done.isCompleted) item8Done.complete();
          },
          onError: (Object error, StackTrace stack) {
            if (!item8Done.isCompleted) item8Done.completeError(error, stack);
          },
        );
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(item8Bytes, [20, 21]);
        expect(loader.activeReads, 2);

        // 8 -> 7: item8 stays alive as paused neighbor, item7 becomes active.
        // Active item7 reads must preempt item8 and complete immediately.
        pool.activate(0);
        expect(loader.isActiveResource(item7Source.key), isTrue);
        expect(loader.isActiveResource(item8Source.key), isFalse);

        final item7Chunk0 = loader.read(
          item7Source,
          ByteRange(0, 4),
          priority: RangePriority.playback,
        );
        final item7Chunk1 = loader.read(
          item7Source,
          ByteRange(4, 8),
          priority: RangePriority.seek,
        );
        final got7a = await item7Chunk0.stream
            .expand((b) => b)
            .toList()
            .timeout(const Duration(milliseconds: 400));
        final got7b = await item7Chunk1.stream
            .expand((b) => b)
            .toList()
            .timeout(const Duration(milliseconds: 400));
        expect(got7a, [10, 11, 12, 13]);
        expect(got7b, [14, 15, 16, 17]);

        // Paused item8's open ProgressiveRead resumes seamlessly after preemption
        // and delivers all 12 bytes in order without throwing.
        transport.releaseHoldFor(item8Source.key);
        await item8Done.future.timeout(const Duration(seconds: 2));
        expect(item8Bytes, [20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31]);

        // trimMemory evicting paused neighbor must not clear active item7 priority.
        pool.trimMemory();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(loader.isActiveResource(item7Source.key), isTrue);

        await sub.cancel();
        await pool.close();
        await proxy.close();
        await loader.close();
      },
    );

    test(
      'moov-at-EOF cancelled probe persists prefix and grid-aligned chunks so return open and arbitrary seek hit cache with zero upstream requests',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'brighton-moov-eof-test-',
        );
        final cache = FileSpanCache(
          tempDir,
          maxStorageBytes: 1024,
          maxSpanBytes: 16,
        );
        final transport = _ControllableRangeTransport();
        final loader = Mp4RangeLoader(
          transport: transport,
          cache: cache,
          maxConcurrent: 2,
          maxRangeBytes: 4,
        );
        final source = MediaSource(
          uri: Uri(scheme: 'https', host: 'cdn.example', path: '/moov-eof.mp4'),
          expectedETag: '"v1"',
          key: ResourceKey(
            tenant: 'demo',
            permissionScope: 'public',
            contentId: 'moov-eof',
            assetVersion: '1',
          ),
        );
        // 12-byte media: bytes 0..1 are ftyp/mdat header, bytes 1..12 are mdat + EOF moov.
        transport.registerPayload(source.key, [
          0,
          1,
          2,
          3,
          4,
          5,
          6,
          7,
          8,
          9,
          10,
          11,
        ]);

        try {
          // 1. Cold open probes 0..4, receives first 2 bytes, then ExoPlayer
          // cancels to seek to EOF moov (simulating douyin-qiniu-7).
          transport.holdAfterFirstChunkFor(source.key);
          final probe = loader.read(
            source,
            ByteRange(0, 4),
            priority: RangePriority.playback,
          );
          final firstChunk = Completer<List<int>>();
          final probeSub = probe.stream.listen((chunk) {
            if (!firstChunk.isCompleted) firstChunk.complete(chunk);
          }, onError: (Object _) {});
          expect(await firstChunk.future, [0, 1]);
          probe.cancel();
          await probe.settled;
          await probeSub.cancel();
          // Verify cancelled probe persisted its validated [0, 2) prefix.
          final prefixHit = await cache.read(source, ByteRange(0, 2));
          expect(prefixHit?.bytes, [0, 1]);

          // 2. ExoPlayer reads mdat from offset 1 onward via ProgressiveRead.
          // Grid alignment fetches [1, 4), [4, 8), [8, 12).
          transport.releaseHoldFor(source.key);
          final mdatRead = await ProgressiveRead.open(
            loader,
            source,
            rangeHeader: 'bytes=1-',
          );
          final mdatBytes = await mdatRead.stream.expand((b) => b).toList();
          expect(mdatBytes, [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]);
          // Wait for async cache commits to settle.
          await cache.stats();
          final opensAfterCold = transport.openCount;
          expect(opensAfterCold, 4);

          // 3. Return open (bytes=0-) and arbitrary unaligned seek (bytes=2-9)
          // must hit cache via stitched prefix [0, 2) + [1, 4) and grid blocks
          // [4, 8), [8, 12) with ZERO additional upstream network requests.
          final returnOpen = await ProgressiveRead.open(loader, source);
          expect(await returnOpen.stream.expand((b) => b).toList(), [
            0,
            1,
            2,
            3,
            4,
            5,
            6,
            7,
            8,
            9,
            10,
            11,
          ]);
          final seekRead = await ProgressiveRead.open(
            loader,
            source,
            rangeHeader: 'bytes=2-9',
          );
          expect(await seekRead.stream.expand((b) => b).toList(), [
            2,
            3,
            4,
            5,
            6,
            7,
            8,
            9,
          ]);
          expect(transport.openCount, opensAfterCold);
        } finally {
          await loader.close();
          await tempDir.delete(recursive: true);
        }
      },
    );

    test(
      'active lookahead does not thrash a prewarming neighbor holding slot 2 in Mp4RangeLoader(maxConcurrent: 2)',
      () async {
        final transport = _ControllableRangeTransport();
        final loader = Mp4RangeLoader(
          transport: transport,
          maxConcurrent: 2,
          maxRangeBytes: 4,
        );
        final item7 = MediaSource(
          uri: Uri(scheme: 'https', host: 'cdn.example', path: '/item7.mp4'),
          key: ResourceKey(
            tenant: 'demo',
            permissionScope: 'public',
            contentId: 'item7',
            assetVersion: '1',
          ),
        );
        final item8 = MediaSource(
          uri: Uri(scheme: 'https', host: 'cdn.example', path: '/item8.mp4'),
          key: ResourceKey(
            tenant: 'demo',
            permissionScope: 'public',
            contentId: 'item8',
            assetVersion: '1',
          ),
        );
        transport.registerPayload(item7.key, [0, 1, 2, 3, 4, 5, 6, 7]);
        transport.registerPayload(item8.key, [10, 11, 12, 13]);

        loader.setActiveResource(item7.key);
        transport.holdAfterFirstChunkFor(item7.key);
        transport.holdAfterFirstChunkFor(item8.key);

        // Slot 1: active item7 chunk 0; Slot 2: prewarming neighbor item8 chunk 0.
        final item7Chunk0 = loader.read(
          item7,
          ByteRange(0, 4),
          priority: RangePriority.playback,
        );
        final item8Chunk0 = loader.read(
          item8,
          ByteRange(0, 4),
          priority: RangePriority.prefetch,
        );
        final sub7 = item7Chunk0.stream.listen((_) {});
        final item8Future = item8Chunk0.stream.expand((b) => b).toList();
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(loader.activeReads, 2);

        // Active item7 queues speculative lookahead (chunk 1) while chunk 0 is
        // already in-flight on slot 1 -> must NOT preempt item8 on slot 2.
        final item7Lookahead = loader.read(
          item7,
          ByteRange(4, 8),
          priority: RangePriority.playback,
        );
        final item7LookaheadFuture = item7Lookahead.stream
            .expand((b) => b)
            .toList();
        await Future<void>.delayed(const Duration(milliseconds: 30));

        // Release both: item8 completes its first chunk without ever being cancelled,
        // and item7 lookahead completes right after.
        transport.releaseHoldFor(item8.key);
        transport.releaseHoldFor(item7.key);
        expect(await item8Future, [10, 11, 12, 13]);
        expect(await item7LookaheadFuture, [4, 5, 6, 7]);
        expect(transport.openCount, 3);

        await sub7.cancel();
        await loader.close();
      },
    );

    test(
      'non-active prewarmed neighbor waiting on active item stays on PROXY without init_timeout fallback',
      () async {
        final queuedAdapter = _FakeRecoverableProxyAdapter()
          ..activeUpstream = true
          ..upstreamBytes = 0;
        final controller = BrightonVideoController(
          sourceUrl: Uri(
            scheme: 'https',
            host: 'cdn.example',
            path: '/leedon-green.mp4',
          ).toString(),
          mediaId: 'leedon-green',
          autoPlay: false,
          playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
          cacheAdapter: queuedAdapter,
          proxyTimeout: const Duration(milliseconds: 40),
          initializationTimeout: const Duration(milliseconds: 300),
          playerFactory: (uri, headers, type) => _FakeProgressPlayer(
            uri,
            initDelay: const Duration(milliseconds: 140),
          ),
        );
        controller.setActivePlayback(false);
        await controller.initialize();
        expect(controller.isInitialized, isTrue);
        expect(controller.isUsingLocalProxy, isTrue);
        expect(controller.metrics.fallbackCount, 0);
        expect(controller.metrics.lastFallbackReason, isNull);
        await controller.close();
      },
    );

    test(
      'non-active prewarm timeout parks without direct fallback and activates on PROXY with 2-decoder budget and 8->7->8 round-trip',
      () async {
        var liveDecoders = 0;
        var peakDecoders = 0;
        var item8PlayerCreates = 0;
        final item7Adapter = _FakeRecoverableProxyAdapter()
          ..activeUpstream = true
          ..upstreamBytes = 1048576;
        final item8Adapter = _FakeRecoverableProxyAdapter()
          ..activeUpstream = true
          ..upstreamBytes = 0;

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
            mediaId: item,
            autoPlay: autoPlay,
            playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
            cacheAdapter: item == 'item7' ? item7Adapter : item8Adapter,
            proxyTimeout: const Duration(milliseconds: 40),
            initializationTimeout: const Duration(milliseconds: 120),
            playerFactory: (uri, headers, type) {
              liveDecoders++;
              if (liveDecoders > peakDecoders) peakDecoders = liveDecoders;
              if (item == 'item8') {
                item8PlayerCreates++;
                // First attempt (non-active prewarm) exceeds 120ms timeout.
                // Second attempt (active user swipe) completes quickly on PROXY.
                final delay = item8PlayerCreates == 1
                    ? const Duration(milliseconds: 500)
                    : const Duration(milliseconds: 25);
                return _FakeProgressPlayer(
                  uri,
                  initDelay: delay,
                  onDispose: () => liveDecoders--,
                );
              }
              return _FakeProgressPlayer(
                uri,
                initDelay: const Duration(milliseconds: 15),
                onDispose: () => liveDecoders--,
              );
            },
          ),
        );

        await pool.setItems(['item7', 'item8']);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(pool.activeController?.isInitialized, isTrue);
        expect(pool.activeController?.isUsingLocalProxy, isTrue);
        await pool.activeController!.seekTo(const Duration(seconds: 12));
        await Future<void>.delayed(const Duration(milliseconds: 20));

        // Wait well past item8's 120ms prewarm initializationTimeout while still on item7.
        await Future<void>.delayed(const Duration(milliseconds: 220));
        final parkedItem8 = pool.controllerAt(1)!;
        expect(parkedItem8.isInitialized, isFalse);
        expect(parkedItem8.hasError, isFalse);
        expect(parkedItem8.metrics.fallbackCount, 0);
        expect(parkedItem8.metrics.lastFallbackReason, isNull);
        expect(item8PlayerCreates, 1);
        expect(liveDecoders, 1);

        // Confirm parked non-active neighbor does not loop/retry on its own.
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(item8PlayerCreates, 1);
        expect(parkedItem8.metrics.fallbackCount, 0);

        // User swipes 7 -> 8 after prewarm timeout: item8 initializes fresh on PROXY.
        item8Adapter.upstreamBytes = 2097152;
        pool.activate(1);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(pool.activeIndex, 1);
        expect(pool.activeController?.isInitialized, isTrue);
        expect(pool.activeController?.isUsingLocalProxy, isTrue);
        expect(pool.activeController?.isPlaying, isTrue);
        expect(pool.activeController?.metrics.fallbackCount, 0);
        expect(item8PlayerCreates, 2);
        expect(peakDecoders, lessThanOrEqualTo(2));

        // Swipe back 8 -> 7: item7 restores 12s on PROXY.
        pool.activate(0);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(pool.activeIndex, 0);
        expect(pool.activeController?.isInitialized, isTrue);
        expect(pool.activeController?.isUsingLocalProxy, isTrue);
        expect(pool.activeController?.position, const Duration(seconds: 12));
        expect(pool.activeController?.metrics.fallbackCount, 0);

        // Swipe forward 7 -> 8 again: item8 remains on PROXY.
        pool.activate(1);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(pool.activeIndex, 1);
        expect(pool.activeController?.isInitialized, isTrue);
        expect(pool.activeController?.isUsingLocalProxy, isTrue);
        expect(pool.activeController?.metrics.fallbackCount, 0);
        expect(peakDecoders, lessThanOrEqualTo(2));

        await pool.close();
        expect(liveDecoders, 0);
      },
    );

    test(
      'activating a prewarming neighbor right before or at the prewarm timeout boundary grants one fresh active PROXY budget without direct fallback',
      () async {
        // Case A: Activated at ~75% of prewarm initializationTimeout; proxy init
        // completes after the original 120ms prewarm deadline (~165ms total),
        // inside the single fresh active budget granted on promotion.
        var liveDecoders = 0;
        var peakDecoders = 0;
        var activeTicks = 0;
        final item8Adapter = _FakeRecoverableProxyAdapter()
          ..activeUpstream = true
          ..upstreamBytesProvider = () => (++activeTicks) * 65536;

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
            mediaId: item,
            autoPlay: autoPlay,
            playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
            cacheAdapter: item == 'item8'
                ? item8Adapter
                : (_FakeRecoverableProxyAdapter()..activeUpstream = true),
            proxyTimeout: const Duration(milliseconds: 40),
            initializationTimeout: const Duration(milliseconds: 120),
            playerFactory: (uri, headers, type) {
              liveDecoders++;
              if (liveDecoders > peakDecoders) peakDecoders = liveDecoders;
              return _FakeProgressPlayer(
                uri,
                initDelay: item == 'item8'
                    ? const Duration(milliseconds: 165)
                    : const Duration(milliseconds: 10),
                onDispose: () => liveDecoders--,
              );
            },
          ),
        );

        await pool.setItems(['item7', 'item8']);
        // Wait ~90ms (75% of item8's 120ms prewarm timeout), then activate item8.
        await Future<void>.delayed(const Duration(milliseconds: 90));
        pool.activate(1);
        await Future<void>.delayed(const Duration(milliseconds: 150));

        expect(pool.activeIndex, 1);
        expect(pool.activeController?.isInitialized, isTrue);
        expect(pool.activeController?.isUsingLocalProxy, isTrue);
        expect(pool.activeController?.isPlaying, isTrue);
        expect(pool.activeController?.metrics.fallbackCount, 0);
        expect(peakDecoders, lessThanOrEqualTo(2));
        await pool.close();
        expect(liveDecoders, 0);

        // Case B: Simultaneous race where stale prewarm proxy throws right after
        // activation promotes the controller -> waits for release and retries PROXY once.
        var raceLive = 0;
        var racePeak = 0;
        var raceCreates = 0;
        final prewarmFailGate = Completer<void>();
        final raceAdapter = _FakeRecoverableProxyAdapter()
          ..activeUpstream = false;
        final raceController = BrightonVideoController(
          sourceUrl: Uri(
            scheme: 'https',
            host: 'cdn.example',
            path: '/item8-race.mp4',
          ).toString(),
          mediaId: 'item8-race',
          autoPlay: false,
          playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
          cacheAdapter: raceAdapter,
          proxyTimeout: const Duration(milliseconds: 50),
          initializationTimeout: const Duration(milliseconds: 150),
          playerFactory: (uri, headers, type) {
            raceCreates++;
            raceLive++;
            if (raceLive > racePeak) racePeak = raceLive;
            if (raceCreates == 1) {
              return _FakeProgressPlayer(
                uri,
                initGate: prewarmFailGate,
                initError: TimeoutException('prewarm timed out at boundary'),
                onDispose: () => raceLive--,
              );
            }
            return _FakeProgressPlayer(
              uri,
              initDelay: const Duration(milliseconds: 15),
              onDispose: () => raceLive--,
            );
          },
        );
        raceController.setActivePlayback(false);
        final initFuture = raceController.initialize();
        await Future<void>.delayed(const Duration(milliseconds: 15));
        // Promote to active right as the prewarm attempt times out.
        raceController.setActivePlayback(true);
        prewarmFailGate.complete();
        await initFuture;

        expect(raceCreates, 2);
        expect(raceController.isInitialized, isTrue);
        expect(raceController.isUsingLocalProxy, isTrue);
        expect(raceController.metrics.fallbackCount, 0);
        expect(racePeak, 1);
        await raceController.close();
        expect(raceLive, 0);
      },
    );

    test(
      'genuine active proxy timeout still falls back to DIRECT with bounded budget even after promotion from prewarm',
      () async {
        var proxyAttempts = 0;
        var directAttempts = 0;
        final stalledAdapter = _FakeRecoverableProxyAdapter()
          ..activeUpstream = true
          ..upstreamBytes = 0;
        final controller = BrightonVideoController(
          sourceUrl: Uri(
            scheme: 'https',
            host: 'cdn.example',
            path: '/item8-genuine-fail.mp4',
          ).toString(),
          mediaId: 'item8-genuine-fail',
          autoPlay: false,
          playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
          cacheAdapter: stalledAdapter,
          proxyTimeout: const Duration(milliseconds: 40),
          initializationTimeout: const Duration(milliseconds: 120),
          playerFactory: (uri, headers, type) {
            if (uri.host == '127.0.0.1') {
              proxyAttempts++;
              return _FakeProgressPlayer(
                uri,
                initDelay: const Duration(milliseconds: 600),
              );
            }
            directAttempts++;
            return _FakeProgressPlayer(
              uri,
              initDelay: const Duration(milliseconds: 10),
            );
          },
        );

        controller.setActivePlayback(false);
        final initFuture = controller.initialize();
        // Promote to active during prewarm, while proxy upstream stays stalled.
        await Future<void>.delayed(const Duration(milliseconds: 60));
        controller.setActivePlayback(true);
        await initFuture.timeout(const Duration(seconds: 2));

        expect(proxyAttempts, 1);
        expect(directAttempts, 1);
        expect(controller.isInitialized, isTrue);
        expect(controller.isUsingLocalProxy, isFalse);
        expect(controller.metrics.fallbackCount, 1);
        expect(
          controller.metrics.lastFallbackReason,
          BrightonFallbackReason.proxyInitTimeout,
        );
        await controller.close();
      },
    );

    test(
      'runtime proxy error performs at most one bounded same-proxy reopen releasing old decoder first, and falls back to DIRECT on second or reopen failure',
      () async {
        // Part A & B: First runtime error reopens on same PROXY URI after
        // releasing old player, restores position & playback; second runtime
        // error falls back to DIRECT without retrying proxy again.
        var liveDecoders = 0;
        var peakDecoders = 0;
        final createdUris = <Uri>[];
        final createdPlayers = <_FakeProgressPlayer>[];
        final adapter = _FakeRecoverableProxyAdapter()
          ..activeUpstream = true
          ..upstreamBytes = 1048576;
        final controller = BrightonVideoController(
          sourceUrl: Uri(
            scheme: 'https',
            host: 'cdn.example',
            path: '/item7-runtime-reopen.mp4',
          ).toString(),
          mediaId: 'item7-runtime-reopen',
          autoPlay: true,
          playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
          cacheAdapter: adapter,
          playerFactory: (uri, headers, type) {
            createdUris.add(uri);
            liveDecoders++;
            if (liveDecoders > peakDecoders) peakDecoders = liveDecoders;
            final player = _FakeProgressPlayer(
              uri,
              onDispose: () => liveDecoders--,
            );
            createdPlayers.add(player);
            return player;
          },
        );

        await controller.initialize();
        await controller.seekTo(const Duration(seconds: 14));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(controller.isUsingLocalProxy, isTrue);
        expect(controller.position, const Duration(seconds: 14));
        expect(controller.isPlaying, isTrue);

        // 1st runtime error (e.g. Media3 Mp4Extractor desync on loop/resume):
        // old decoder must release BEFORE fresh same-proxy player is created.
        createdPlayers.last.emitError('ExoPlaybackException: Source error');
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(createdUris.length, 2);
        expect(createdUris[1].host, '127.0.0.1');
        expect(peakDecoders, 1);
        expect(liveDecoders, 1);
        expect(controller.isInitialized, isTrue);
        expect(controller.isUsingLocalProxy, isTrue);
        expect(controller.isPlaying, isTrue);
        expect(controller.position, const Duration(seconds: 14));
        expect(controller.metrics.fallbackCount, 0);

        // 2nd runtime error on same generation must NOT loop proxy reopen;
        // it must fall back to DIRECT and restore saved position.
        createdPlayers.last.emitPosition(const Duration(seconds: 16));
        await Future<void>.delayed(const Duration(milliseconds: 10));
        createdPlayers.last.emitError('ExoPlaybackException: Source error');
        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(createdUris.length, 3);
        expect(createdUris[2].host, 'cdn.example');
        expect(controller.isInitialized, isTrue);
        expect(controller.isUsingLocalProxy, isFalse);
        expect(controller.isPlaying, isTrue);
        expect(controller.position, const Duration(seconds: 16));
        expect(controller.metrics.fallbackCount, 1);
        expect(
          controller.metrics.lastFallbackReason,
          BrightonFallbackReason.proxyRuntimeError,
        );
        await controller.close();
        expect(liveDecoders, 0);

        // Part C: If the single same-proxy reopen itself fails to initialize,
        // it must fall back cleanly to DIRECT without deadlocking.
        var failLive = 0;
        var failProxyCreates = 0;
        final failPlayers = <_FakeProgressPlayer>[];
        final failController = BrightonVideoController(
          sourceUrl: Uri(
            scheme: 'https',
            host: 'cdn.example',
            path: '/item7-reopen-fails.mp4',
          ).toString(),
          mediaId: 'item7-reopen-fails',
          autoPlay: true,
          playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
          cacheAdapter: _FakeRecoverableProxyAdapter()..activeUpstream = false,
          playerFactory: (uri, headers, type) {
            failLive++;
            if (uri.host == '127.0.0.1') {
              failProxyCreates++;
              final p = _FakeProgressPlayer(
                uri,
                initError: failProxyCreates == 2
                    ? StateError('proxy genuinely broken')
                    : null,
                onDispose: () => failLive--,
              );
              failPlayers.add(p);
              return p;
            }
            final p = _FakeProgressPlayer(uri, onDispose: () => failLive--);
            failPlayers.add(p);
            return p;
          },
        );
        await failController.initialize();
        await failController.seekTo(const Duration(seconds: 9));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        failPlayers.first.emitError('ExoPlaybackException: Source error');
        await Future<void>.delayed(const Duration(milliseconds: 80));
        expect(failProxyCreates, 2);
        expect(failController.isInitialized, isTrue);
        expect(failController.isUsingLocalProxy, isFalse);
        expect(failController.position, const Duration(seconds: 9));
        expect(failController.metrics.fallbackCount, 1);
        await failController.close();
        expect(failLive, 0);
      },
    );

    test(
      'active item init encountering recoverable local Range proxy error after delivering bytes retries same PROXY once from 0 preserving pending seek, while unhealthy proxy falls back to DIRECT',
      () async {
        // Case 1: Active item init receives cached bytes from local Range proxy
        // then hits Media3 416 / Source error -> releases old native player first,
        // retries same PROXY once within total budget, preserves pending seek (12s).
        var liveDecoders = 0;
        var peakDecoders = 0;
        var proxyCreates = 0;
        final createdUris = <Uri>[];
        final healthyAdapter = _FakeRecoverableProxyAdapter()
          ..activeUpstream = true
          ..upstreamBytes = 0;
        final controller = BrightonVideoController(
          sourceUrl: Uri(
            scheme: 'https',
            host: 'cdn.example',
            path: '/item7-init-416.mp4',
          ).toString(),
          mediaId: 'item7-init-416',
          autoPlay: true,
          playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
          cacheAdapter: healthyAdapter,
          playerFactory: (uri, headers, type) {
            createdUris.add(uri);
            liveDecoders++;
            if (liveDecoders > peakDecoders) peakDecoders = liveDecoders;
            if (uri.host == '127.0.0.1') {
              proxyCreates++;
              if (proxyCreates == 1) {
                // Simulate local proxy delivering cached bytes before Media3
                // desyncs on byte 40 -> 554779944 (416 / Source error).
                healthyAdapter.upstreamBytes += 4 * 1024 * 1024;
                return _FakeProgressPlayer(
                  uri,
                  initError: StateError('ExoPlaybackException: Source error'),
                  onDispose: () => liveDecoders--,
                );
              }
            }
            return _FakeProgressPlayer(uri, onDispose: () => liveDecoders--);
          },
        );

        unawaited(controller.seekTo(const Duration(seconds: 12)));
        await controller.initialize();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(proxyCreates, 2);
        expect(createdUris.length, 2);
        expect(createdUris.every((u) => u.host == '127.0.0.1'), isTrue);
        expect(peakDecoders, 1);
        expect(liveDecoders, 1);
        expect(controller.isInitialized, isTrue);
        expect(controller.isUsingLocalProxy, isTrue);
        expect(controller.isPlaying, isTrue);
        expect(controller.position, const Duration(seconds: 12));
        expect(controller.metrics.fallbackCount, 0);
        await controller.close();
        expect(liveDecoders, 0);

        // Case 2: Unhealthy proxy (0 bytes delivered during attempt) must NOT
        // retry same proxy — falls back immediately to DIRECT.
        var unhealthyProxyCreates = 0;
        var unhealthyDirectCreates = 0;
        final unhealthyController = BrightonVideoController(
          sourceUrl: Uri(
            scheme: 'https',
            host: 'cdn.example',
            path: '/item7-unhealthy-proxy.mp4',
          ).toString(),
          mediaId: 'item7-unhealthy-proxy',
          autoPlay: true,
          playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
          cacheAdapter: _FakeRecoverableProxyAdapter()
            ..activeUpstream = false
            ..upstreamBytes = 0,
          playerFactory: (uri, headers, type) {
            if (uri.host == '127.0.0.1') {
              unhealthyProxyCreates++;
              return _FakeProgressPlayer(
                uri,
                initError: StateError('ExoPlaybackException: Source error'),
              );
            }
            unhealthyDirectCreates++;
            return _FakeProgressPlayer(uri);
          },
        );
        await unhealthyController.initialize();
        expect(unhealthyProxyCreates, 1);
        expect(unhealthyDirectCreates, 1);
        expect(unhealthyController.isInitialized, isTrue);
        expect(unhealthyController.isUsingLocalProxy, isFalse);
        expect(unhealthyController.metrics.fallbackCount, 1);
        await unhealthyController.close();

        // Case 3: Persistent error on the single same-proxy retry falls back
        // cleanly to DIRECT (no loop).
        var persistentProxyCreates = 0;
        var persistentDirectCreates = 0;
        final persistentAdapter = _FakeRecoverableProxyAdapter()
          ..activeUpstream = true
          ..upstreamBytes = 0;
        final persistentController = BrightonVideoController(
          sourceUrl: Uri(
            scheme: 'https',
            host: 'cdn.example',
            path: '/item7-persistent-416.mp4',
          ).toString(),
          mediaId: 'item7-persistent-416',
          autoPlay: true,
          playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
          cacheAdapter: persistentAdapter,
          playerFactory: (uri, headers, type) {
            if (uri.host == '127.0.0.1') {
              persistentProxyCreates++;
              persistentAdapter.upstreamBytes += 1024 * 1024;
              return _FakeProgressPlayer(
                uri,
                initError: StateError('ParserException: NoDeclaredBrand'),
              );
            }
            persistentDirectCreates++;
            return _FakeProgressPlayer(uri);
          },
        );
        await persistentController.initialize();
        expect(persistentProxyCreates, 2);
        expect(persistentDirectCreates, 1);
        expect(persistentController.isInitialized, isTrue);
        expect(persistentController.isUsingLocalProxy, isFalse);
        expect(persistentController.metrics.fallbackCount, 1);
        await persistentController.close();
      },
    );

    test(
      'adaptivePreloadDirection redirects the single prewarm slot behind on backward swipes within 2-slot budget and pre-seeks saved positions',
      () async {
        final players = <String, List<_FakeProgressPlayer>>{};
        final pool = BrightonFeedPrewarmPool<String>(
          itemKeyBuilder: (item) => item,
          preloadAhead: 1,
          preloadBehind: 0,
          adaptivePreloadDirection: true,
          controllerBuilder: (item, autoPlay) => BrightonVideoController(
            sourceUrl: Uri(
              scheme: 'https',
              host: 'cdn.example',
              path: '/$item.mp4',
            ).toString(),
            autoPlay: autoPlay,
            playerFactory: (uri, headers, type) {
              final p = _FakeProgressPlayer(uri);
              (players[item] ??= []).add(p);
              return p;
            },
          ),
        );

        await pool.setItems(['v0', 'v1', 'v2', 'v3']);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        // Forward sweep 0 -> 1 -> 2 -> 3 records saved positions on v0, v1, v2.
        await pool.activeController!.seekTo(const Duration(seconds: 5));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        pool.activate(1);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(pool.warmSlotCount, lessThanOrEqualTo(2));
        expect(pool.controllerAt(2), isNotNull);
        await pool.activeController!.seekTo(const Duration(seconds: 11));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        pool.activate(2);
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await pool.activeController!.seekTo(const Duration(seconds: 17));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        pool.activate(3);
        await Future<void>.delayed(const Duration(milliseconds: 30));

        // First backward turn 3 -> 2 redirects the single prewarm slot to v1
        // (evicting v3) and pre-seeks v1 to its saved 11s position.
        pool.activate(2);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(pool.warmSlotCount, 2);
        expect(pool.controllerAt(3), isNull);
        final prewarmedV1 = pool.controllerAt(1)!;
        expect(prewarmedV1.isInitialized, isTrue);
        expect(prewarmedV1.isPlayRequested, isFalse);
        expect(prewarmedV1.position, const Duration(seconds: 11));

        // Consecutive backward swipe 2 -> 1 reuses prewarmedV1 without recreating it
        // and immediately prewarms v0 at its saved 5s position.
        pool.activate(1);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(pool.warmSlotCount, 2);
        expect(identical(pool.activeController, prewarmedV1), isTrue);
        expect(prewarmedV1.isPlayRequested, isTrue);
        expect(prewarmedV1.position, const Duration(seconds: 11));
        expect(pool.controllerAt(2), isNull);
        final prewarmedV0 = pool.controllerAt(0)!;
        expect(prewarmedV0.isInitialized, isTrue);
        expect(prewarmedV0.position, const Duration(seconds: 5));

        // Reaching index 0 reuses prewarmedV0 and falls back to prewarming index 1.
        pool.activate(0);
        await Future<void>.delayed(const Duration(milliseconds: 40));
        expect(pool.warmSlotCount, 2);
        expect(identical(pool.activeController, prewarmedV0), isTrue);
        expect(prewarmedV0.position, const Duration(seconds: 5));
        expect(pool.controllerAt(1), isNotNull);

        await pool.close();
      },
    );
  });
}

class _NoopRangeTransport implements RangeTransport {
  @override
  RangeTransportOperation open(MediaSource source, ByteRange range) {
    throw UnimplementedError();
  }

  @override
  void close() {}
}

class _ControllableRangeTransport implements RangeTransport {
  final Map<String, List<int>> _payloads = {};
  final Set<String> _heldKeys = {};
  final List<Completer<void>> _gates = [];
  int openCount = 0;

  void registerPayload(ResourceKey key, List<int> bytes) {
    _payloads[key.digest] = bytes;
  }

  void holdAfterFirstChunkFor(ResourceKey key) {
    _heldKeys.add(key.digest);
  }

  void releaseHoldFor(ResourceKey key) {
    _heldKeys.remove(key.digest);
    for (final gate in _gates.toList()) {
      if (!gate.isCompleted) gate.complete();
    }
    _gates.clear();
  }

  @override
  RangeTransportOperation open(MediaSource source, ByteRange range) {
    openCount++;
    final data = _payloads[source.key.digest]!;
    final slice = data.sublist(range.start, range.endExclusive);
    final hold = _heldKeys.contains(source.key.digest);
    final gate = hold ? Completer<void>() : null;
    if (gate != null) _gates.add(gate);
    return _ControllableRangeOperation(
      totalLength: data.length,
      range: range,
      slice: slice,
      midChunkGate: gate,
    );
  }

  @override
  void close() {
    for (final gate in _gates.toList()) {
      if (!gate.isCompleted) gate.complete();
    }
    _gates.clear();
  }
}

class _ControllableRangeOperation implements RangeTransportOperation {
  _ControllableRangeOperation({
    required this.totalLength,
    required this.range,
    required this.slice,
    this.midChunkGate,
  }) {
    _response.complete(
      RawRangeResponse(
        statusCode: 206,
        headers: {
          'content-type': 'video/mp4',
          'content-range':
              'bytes ${range.start}-${range.endExclusive - 1}/$totalLength',
          'content-length': '${slice.length}',
          'etag': '"v1"',
        },
        body: _body(),
      ),
    );
  }

  final int totalLength;
  final ByteRange range;
  final List<int> slice;
  final Completer<void>? midChunkGate;
  final _response = Completer<RawRangeResponse>();
  final _settled = Completer<void>();
  bool _cancelled = false;

  Stream<List<int>> _body() async* {
    try {
      if (midChunkGate != null && slice.length > 2) {
        yield slice.sublist(0, 2);
        await midChunkGate!.future;
        if (_cancelled) throw RangeRequestCancelled();
        yield slice.sublist(2);
      } else {
        yield slice;
      }
    } finally {
      if (!_settled.isCompleted) _settled.complete();
    }
  }

  @override
  Future<RawRangeResponse> get response => _response.future;

  @override
  Future<void> get settled => _settled.future;

  @override
  void cancel() {
    _cancelled = true;
    if (midChunkGate != null && !midChunkGate!.isCompleted) {
      midChunkGate!.complete();
    }
    if (!_settled.isCompleted) _settled.complete();
  }
}

class _FakeRecoverableProxyAdapter extends DirectVideoCacheAdapter
    implements VideoCacheLifecycleAdapter, VideoCacheProxyHealth {
  bool needsRestart = false;
  bool activeUpstream = false;
  int upstreamBytes = 0;
  int Function()? upstreamBytesProvider;
  Object? resolveError;
  int recoverCalls = 0;

  @override
  Future<Uri> resolvePlayableUri(
    String original, {
    Map<String, String>? headers,
    bool? preferProxy,
  }) async {
    if (resolveError != null) throw resolveError!;
    if (preferProxy == false) return Uri.parse(original);
    return Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: 45678,
      path: '/token/media.mp4',
    );
  }

  @override
  Future<bool> recoverIfNeeded() async {
    recoverCalls++;
    if (!needsRestart) return false;
    needsRestart = false;
    return true;
  }

  @override
  bool hasActiveUpstreamRequest(String original) => activeUpstream;

  @override
  int activeUpstreamBytes(String original) =>
      upstreamBytesProvider?.call() ?? upstreamBytes;
}

class _FakeProgressPlayer extends VideoPlayerController {
  _FakeProgressPlayer(
    super.dataSource, {
    this.initGate,
    this.initDelay = Duration.zero,
    this.initError,
    this.onDispose,
  }) : super.networkUrl();

  final Completer<void>? initGate;
  final Duration initDelay;
  final Object? initError;
  final VoidCallback? onDispose;
  bool _disposedOnce = false;

  @override
  Future<void> initialize() async {
    if (initGate != null) {
      await initGate!.future;
    }
    if (initDelay > Duration.zero) {
      await Future<void>.delayed(initDelay);
    }
    if (initError != null) {
      throw initError!;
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
    if (!_disposedOnce) {
      _disposedOnce = true;
      onDispose?.call();
    }
    await super.dispose();
  }

  void emitPosition(Duration position) {
    value = value.copyWith(position: position);
  }

  void emitError(String description) {
    value = value.copyWith(
      isInitialized: false,
      isPlaying: false,
      errorDescription: description,
    );
  }
}

class _StubFeedController extends BrightonVideoController {
  _StubFeedController(
    String id, {
    super.autoPlay = false,
    this.initGate,
    this.closeGate,
  }) : super(sourceUrl: 'asset:///assets/$id.mp4');

  final Completer<void>? initGate;
  final Completer<void>? closeGate;
  bool closed = false;
  bool _ready = false;
  int initializeCalls = 0;

  @override
  bool get isInitialized => _ready;

  @override
  bool get isPlaying => _ready && isPlayRequested;

  @override
  Future<void> initialize() async {
    initializeCalls++;
    if (initGate != null) {
      await initGate!.future;
    }
    if (isDisposed) return;
    _ready = true;
    notifyListeners();
  }

  @override
  Future<void> close() async {
    if (closeGate != null) {
      await closeGate!.future;
    }
    closed = true;
    dispose();
  }
}
