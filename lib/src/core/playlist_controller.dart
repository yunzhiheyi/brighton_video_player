import 'dart:async';

import 'package:flutter/foundation.dart';

import '../controller.dart';
import 'playback_history_store.dart';

/// Repeat policy for [BrightonPlaylistController].
enum BrightonPlaylistRepeatMode { none, repeatAll, repeatOne }

/// Immutable media descriptor managed by [BrightonPlaylistController].
class BrightonPlaylistItem {
  const BrightonPlaylistItem({
    required this.id,
    required this.sourceUrl,
    this.posterUrl,
    this.title,
    this.httpHeaders,
    this.customCacheId,
  });

  final String id;
  final String sourceUrl;
  final String? posterUrl;
  final String? title;
  final Map<String, String>? httpHeaders;
  final String? customCacheId;
}

typedef BrightonPlaylistControllerBuilder =
    BrightonVideoController Function(BrightonPlaylistItem item, bool autoPlay);

/// Standalone playlist & continuous-playback coordinator.
///
/// Handles ordered playback, auto-advance on completion, repeat modes
/// (`none` / `repeatAll` / `repeatOne`), optional resume-position persistence
/// via [BrightonPlaybackHistoryStore], and safe async release between items.
class BrightonPlaylistController extends ChangeNotifier {
  BrightonPlaylistController({
    List<BrightonPlaylistItem> items = const [],
    int initialIndex = 0,
    this._repeatMode = BrightonPlaylistRepeatMode.none,
    this.autoAdvance = true,
    this.restartThreshold = const Duration(seconds: 3),
    this.historyStore,
    this.controllerBuilder,
  }) : _items = List<BrightonPlaylistItem>.unmodifiable(items),
       _currentIndex = items.isEmpty
           ? -1
           : initialIndex.clamp(0, items.length - 1) {
    if (historyStore != null) {
      _historyBinder = BrightonPlaybackHistoryBinder(store: historyStore!);
    }
  }

  final bool autoAdvance;
  final Duration restartThreshold;
  final BrightonPlaybackHistoryStore? historyStore;
  final BrightonPlaylistControllerBuilder? controllerBuilder;

  List<BrightonPlaylistItem> _items;
  int _currentIndex;
  BrightonPlaylistRepeatMode _repeatMode;
  BrightonVideoController? _activeController;
  BrightonPlaybackHistoryBinder? _historyBinder;
  bool _completedHandled = false;
  bool _disposed = false;
  int _switchGeneration = 0;
  Future<void>? _disposeTask;

  List<BrightonPlaylistItem> get items => _items;
  int get currentIndex => _currentIndex;
  BrightonPlaylistRepeatMode get repeatMode => _repeatMode;
  BrightonVideoController? get activeController => _activeController;
  BrightonPlaylistItem? get currentItem =>
      (_currentIndex >= 0 && _currentIndex < _items.length)
      ? _items[_currentIndex]
      : null;

  bool get hasNext {
    if (_items.isEmpty || _currentIndex < 0) return false;
    if (_repeatMode == BrightonPlaylistRepeatMode.repeatAll) return true;
    return _currentIndex + 1 < _items.length;
  }

  bool get hasPrevious {
    if (_items.isEmpty || _currentIndex < 0) return false;
    if (_repeatMode == BrightonPlaylistRepeatMode.repeatAll) return true;
    return _currentIndex > 0;
  }

  void setRepeatMode(BrightonPlaylistRepeatMode mode) {
    if (_disposed || _repeatMode == mode) return;
    _repeatMode = mode;
    notifyListeners();
  }

  void cycleRepeatMode() {
    const values = BrightonPlaylistRepeatMode.values;
    setRepeatMode(values[(_repeatMode.index + 1) % values.length]);
  }

  /// Replaces the playlist items and optionally opens [initialIndex].
  Future<void> setItems(
    List<BrightonPlaylistItem> items, {
    int initialIndex = 0,
    bool autoPlay = false,
  }) async {
    if (_disposed) return;
    _items = List<BrightonPlaylistItem>.unmodifiable(items);
    if (_items.isEmpty) {
      _currentIndex = -1;
      await _releaseActive();
      if (!_disposed) notifyListeners();
      return;
    }
    final target = initialIndex.clamp(0, _items.length - 1);
    await playAt(target, autoPlay: autoPlay);
  }

  /// Switches to the item at [index], cleanly releasing the previous controller.
  Future<void> playAt(int index, {bool autoPlay = true}) async {
    if (_disposed || index < 0 || index >= _items.length) return;
    final generation = ++_switchGeneration;
    _currentIndex = index;
    _completedHandled = false;

    await _releaseActive();
    if (_disposed || generation != _switchGeneration) return;

    final item = _items[index];
    final nextController =
        controllerBuilder?.call(item, autoPlay) ??
        BrightonVideoController(
          sourceUrl: item.sourceUrl,
          autoPlay: autoPlay,
          httpHeaders: item.httpHeaders,
          customCacheId: item.customCacheId,
        );

    _activeController = nextController;
    nextController.addListener(_onActiveControllerChanged);
    notifyListeners();

    // Attach history binder before initialize() so a saved resume position is
    // queued into pendingSeek instead of briefly starting playback from 0:00.
    if (_historyBinder != null) {
      await _historyBinder!.attach(nextController, mediaKey: item.id);
    }
    if (_disposed ||
        generation != _switchGeneration ||
        !identical(_activeController, nextController)) {
      return;
    }

    await nextController.initialize();
    if (_disposed ||
        generation != _switchGeneration ||
        !identical(_activeController, nextController)) {
      return;
    }
  }

  /// Advances to the next item if available, returning true when switched.
  Future<bool> next({bool autoPlay = true}) async {
    if (_disposed || _items.isEmpty) return false;
    if (_currentIndex + 1 < _items.length) {
      await playAt(_currentIndex + 1, autoPlay: autoPlay);
      return true;
    }
    if (_repeatMode == BrightonPlaylistRepeatMode.repeatAll) {
      await playAt(0, autoPlay: autoPlay);
      return true;
    }
    return false;
  }

  /// Restarts the current item if past [restartThreshold], otherwise switches
  /// to the previous item if available.
  Future<bool> previous({bool autoPlay = true}) async {
    if (_disposed || _items.isEmpty) return false;
    final active = _activeController;
    if (active != null && active.position > restartThreshold) {
      await active.seekTo(Duration.zero);
      if (autoPlay) await active.play();
      return true;
    }
    if (_currentIndex > 0) {
      await playAt(_currentIndex - 1, autoPlay: autoPlay);
      return true;
    }
    if (_repeatMode == BrightonPlaylistRepeatMode.repeatAll) {
      await playAt(_items.length - 1, autoPlay: autoPlay);
      return true;
    }
    return false;
  }

  void _onActiveControllerChanged() {
    final active = _activeController;
    if (_disposed || active == null) return;
    if (!active.isCompleted) {
      _completedHandled = false;
      return;
    }
    if (_completedHandled) return;
    _completedHandled = true;

    if (_repeatMode == BrightonPlaylistRepeatMode.repeatOne) {
      unawaited(() async {
        await active.seekTo(Duration.zero);
        await active.play();
      }());
      return;
    }
    if (autoAdvance && hasNext) {
      unawaited(next(autoPlay: true));
    }
  }

  Future<void> _releaseActive() async {
    await _historyBinder?.detach();
    final previous = _activeController;
    _activeController = null;
    if (previous != null) {
      previous.removeListener(_onActiveControllerChanged);
      await previous.close();
    }
  }

  Future<void> _releaseResources() async {
    await _releaseActive();
    await _historyBinder?.dispose();
  }

  Future<void> close() async {
    if (!_disposed) dispose();
    await _disposeTask;
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    ++_switchGeneration;
    _disposeTask = _releaseResources();
    super.dispose();
  }
}
