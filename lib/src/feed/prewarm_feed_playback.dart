import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:video_player/video_player.dart';

import '../controller.dart';
import 'feed_playback.dart';
import 'feed_video_layout.dart';

typedef BrightonPrewarmPlaybackControllerBuilder =
    BrightonVideoController Function(BrightonFeedMedia media, bool autoPlay);

typedef BrightonPrewarmDataPrefetcher =
    Future<void> Function(BrightonFeedMedia media, Future<void> cancelled);

class _WarmEntry {
  _WarmEntry({required this.media, required this.controller});

  final BrightonFeedMedia media;
  final BrightonVideoController controller;
  bool get isReady => !controller.isDisposed && controller.isInitialized;
}

/// Pure-Dart [BrightonFeedPlayback] adapter backed by [BrightonVideoController]
/// with bounded L2 decoder prewarming and optional L1 byte prefetching.
///
/// Plugs directly into [BrightonFeedView] via [BrightonFeedController],
/// combining pull-to-refresh, pagination, and scrubbing with multi-slot
/// prewarming and memory-pressure degradation.
class BrightonPrewarmFeedPlayback extends BrightonFeedPlayback {
  BrightonPrewarmFeedPlayback({
    required this.controllerBuilder,
    this.dataPrefetcher,
    this.maxWarmSlots = 3,
    this.fit = BoxFit.contain,
    this.releaseNeighborsOnBackground = true,
  }) : assert(maxWarmSlots >= 1, 'maxWarmSlots must be at least 1');

  final BrightonPrewarmPlaybackControllerBuilder controllerBuilder;
  final BrightonPrewarmDataPrefetcher? dataPrefetcher;
  final int maxWarmSlots;
  final BoxFit fit;
  final bool releaseNeighborsOnBackground;

  final Map<String, _WarmEntry> _slots = <String, _WarmEntry>{};
  String? _activeKey;
  String? _activeItemId;
  String? _displayedItemId;
  BrightonVideoController? _activeListenerTarget;
  bool _playingIntent = true;
  bool _foreground = true;
  bool _degradedToDataOnly = false;
  bool _closed = false;
  int _selectionGeneration = 0;

  @override
  String? get displayedItemId => _displayedItemId;

  @override
  String? get activeItemId => _activeItemId;

  @override
  bool get playingIntent => _playingIntent;

  @override
  bool get usesDecodedPreload => !_degradedToDataOnly && maxWarmSlots > 1;

  String _mediaKey(BrightonFeedMedia media) =>
      '${media.source.key.digest}:${media.contentLength}';

  void _syncProgressFromActive() {
    if (_closed) return;
    final active = _activeKey == null ? null : _slots[_activeKey!];
    final controller = active?.controller;
    if (controller == null || controller.isDisposed) {
      progress.value = BrightonFeedProgress(itemId: _activeItemId);
      return;
    }
    progress.value = BrightonFeedProgress(
      itemId: _activeItemId,
      position: controller.position,
      duration: controller.duration,
      playing: controller.isPlaying,
      buffering: controller.isBuffering || !controller.isInitialized,
      error: controller.hasError ? controller.errorMessage : null,
    );
  }

  void _attachActiveListener(BrightonVideoController? controller) {
    if (identical(_activeListenerTarget, controller)) return;
    _activeListenerTarget?.removeListener(_syncProgressFromActive);
    _activeListenerTarget = controller;
    controller?.addListener(_syncProgressFromActive);
    _syncProgressFromActive();
  }

  void _touchSlot(String key, _WarmEntry entry) {
    _slots.remove(key);
    _slots[key] = entry;
  }

  Future<void> _evictOverflow({String? protectedKey}) async {
    final limit = _degradedToDataOnly ? 1 : maxWarmSlots;
    final victims = <_WarmEntry>[];
    for (final key in _slots.keys.toList()) {
      if (_slots.length <= limit) break;
      if (key == protectedKey || key == _activeKey) continue;
      final removed = _slots.remove(key);
      if (removed != null) victims.add(removed);
    }
    if (victims.isEmpty) return;
    await Future.wait(
      victims.map((v) => v.controller.close().catchError((Object _) {})),
    ).timeout(const Duration(milliseconds: 500), onTimeout: () => const []);
  }

  Future<void> _evictNonActive() async {
    final victims = <_WarmEntry>[];
    for (final key in _slots.keys.toList()) {
      if (key == _activeKey) continue;
      final removed = _slots.remove(key);
      if (removed != null) victims.add(removed);
    }
    if (victims.isEmpty) return;
    await Future.wait(
      victims.map((v) => v.controller.close().catchError((Object _) {})),
    );
  }

  /// Drops non-active warmed decoders under OS memory pressure.
  Future<void> trimMemory() async {
    if (_closed) return;
    _degradedToDataOnly = true;
    await _evictNonActive();
    notifyListeners();
  }

  @override
  Future<void> open() async {}

  @override
  Future<void> reset() async {
    ++_selectionGeneration;
    _attachActiveListener(null);
    _activeKey = null;
    _activeItemId = null;
    _displayedItemId = null;
    final all = _slots.values.toList();
    _slots.clear();
    await Future.wait(
      all.map((entry) => entry.controller.close().catchError((Object _) {})),
    );
    if (!_closed) notifyListeners();
  }

  @override
  Future<bool> select(String itemId, BrightonFeedMedia media) async {
    if (_closed) return false;
    final generation = ++_selectionGeneration;
    final key = _mediaKey(media);

    // Pause all other slots immediately so only one audio owner exists.
    for (final entry in _slots.entries) {
      if (entry.key != key && !entry.value.controller.isDisposed) {
        unawaited(entry.value.controller.pause());
      }
    }

    var slot = _slots[key];
    if (slot == null || slot.controller.isDisposed) {
      _slots.remove(key);
      await _evictOverflow(protectedKey: key);
      if (_closed || generation != _selectionGeneration) return false;
      final created = controllerBuilder(media, _playingIntent && _foreground);
      slot = _WarmEntry(media: media, controller: created);
      _slots[key] = slot;
    } else {
      _touchSlot(key, slot);
    }

    _activeKey = key;
    _activeItemId = itemId;
    _displayedItemId = itemId;
    _attachActiveListener(slot.controller);
    notifyListeners();

    if (!slot.controller.isInitialized) {
      await slot.controller.initialize();
    }
    if (_closed || generation != _selectionGeneration) return false;
    if (slot.controller.hasError) return false;

    if (_playingIntent && _foreground) {
      await slot.controller.play();
    } else {
      await slot.controller.pause();
    }
    _syncProgressFromActive();
    notifyListeners();
    return true;
  }

  @override
  Future<void> warm(BrightonFeedMedia media) async {
    if (_closed || !_foreground || !usesDecodedPreload) return;
    final key = _mediaKey(media);
    final existing = _slots[key];
    if (existing != null && !existing.controller.isDisposed) {
      _touchSlot(key, existing);
      if (!existing.controller.isInitialized) {
        await existing.controller.initialize();
      }
      return;
    }
    await _evictOverflow(protectedKey: key);
    if (_closed || !_foreground) return;
    final controller = controllerBuilder(media, false);
    final entry = _WarmEntry(media: media, controller: controller);
    _slots[key] = entry;
    await controller.initialize();
    if (!_closed && identical(_slots[key], entry) && _activeKey != key) {
      await controller.pause();
    }
  }

  @override
  Future<bool> prefetchData(
    BrightonFeedMedia media,
    Future<void> cancelled,
  ) async {
    final prefetcher = dataPrefetcher;
    if (_closed || !_foreground || prefetcher == null) return false;
    try {
      await prefetcher(media, cancelled);
      return true;
    } catch (_) {
      return false;
    }
  }

  @override
  bool isReady(BrightonFeedMedia media) =>
      _slots[_mediaKey(media)]?.isReady ?? false;

  @override
  Widget buildVideo(BuildContext context) {
    final active = _activeKey == null ? null : _slots[_activeKey!];
    final controller = active?.controller;
    if (controller == null || controller.isDisposed) {
      return const SizedBox.expand();
    }
    return AnimatedBuilder(
      animation: controller.presentation,
      builder: (context, _) {
        final vp = controller.videoPlayerControllerOrNull;
        if (vp == null || !vp.value.isInitialized) {
          return const SizedBox.expand();
        }
        return BrightonFeedVideoLayout(
          aspectRatio: vp.value.aspectRatio,
          fit: controller.hasCustomVideoFit ? controller.videoFit : fit,
          child: VideoPlayer(vp, key: ValueKey(vp)),
        );
      },
    );
  }

  @override
  Future<void> setPlaying(bool playing) async {
    _playingIntent = playing;
    final active = _activeKey == null ? null : _slots[_activeKey!];
    final controller = active?.controller;
    if (controller != null && !controller.isDisposed) {
      if (playing && _foreground) {
        await controller.play();
      } else {
        await controller.pause();
      }
    }
    _syncProgressFromActive();
    if (!_closed) notifyListeners();
  }

  @override
  Future<bool> seek(Duration position) async {
    final active = _activeKey == null ? null : _slots[_activeKey!];
    final controller = active?.controller;
    if (controller == null ||
        controller.isDisposed ||
        !controller.isInitialized) {
      return false;
    }
    await controller.seekTo(position);
    _syncProgressFromActive();
    return true;
  }

  @override
  Future<void> suspend() async {
    _foreground = false;
    for (final entry in _slots.values) {
      if (!entry.controller.isDisposed) {
        unawaited(entry.controller.pause());
      }
    }
    if (releaseNeighborsOnBackground) {
      await _evictNonActive();
    }
    _syncProgressFromActive();
    if (!_closed) notifyListeners();
  }

  @override
  Future<void> foreground() async {
    _foreground = true;
    _degradedToDataOnly = false;
    final active = _activeKey == null ? null : _slots[_activeKey!];
    if (_playingIntent && active != null && !active.controller.isDisposed) {
      await active.controller.play();
    }
    _syncProgressFromActive();
    if (!_closed) notifyListeners();
  }

  @override
  Map<String, Object?> get diagnostics => {
    'route': 'prewarm_pool_playback',
    'warmSlots': _slots.length,
    'maxWarmSlots': maxWarmSlots,
    'degradedToDataOnly': _degradedToDataOnly,
    'activeItemId': _activeItemId,
    'playingIntent': _playingIntent,
    'foreground': _foreground,
  };

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    ++_selectionGeneration;
    _attachActiveListener(null);
    final all = _slots.values.toList();
    _slots.clear();
    await Future.wait(
      all.map((entry) => entry.controller.close().catchError((Object _) {})),
    );
    progress.dispose();
    super.dispose();
  }
}
