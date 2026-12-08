import 'dart:async';

import 'package:flutter/foundation.dart';

import '../controller.dart';

typedef BrightonFeedPoolControllerBuilder<T> =
    BrightonVideoController Function(T item, bool autoPlay);

/// Cancellation token passed to [BrightonFeedDataPrefetcher] so in-flight
/// L1 byte-prefetch leases can be aborted immediately on swipe, backgrounding,
/// or pool disposal.
class BrightonFeedPrefetchToken {
  bool _cancelled = false;
  final List<VoidCallback> _cancelCallbacks = [];

  bool get isCancelled => _cancelled;

  /// Registers [callback] to run immediately if this token is cancelled.
  void onCancel(VoidCallback callback) {
    if (_cancelled) {
      callback();
      return;
    }
    _cancelCallbacks.add(callback);
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final callbacks = List<VoidCallback>.of(_cancelCallbacks);
    _cancelCallbacks.clear();
    for (final callback in callbacks) {
      try {
        callback();
      } catch (_) {}
    }
  }
}

/// Callback invoked by [BrightonFeedPrewarmPool] to prefetch L1 head bytes for
/// upcoming items beyond the active decoder window.
typedef BrightonFeedDataPrefetcher<T> =
    Future<void> Function(T item, BrightonFeedPrefetchToken token);

/// Bounded sliding-window controller pool for vertical short-video feeds.
///
/// Combines two tiers of preloading:
/// - **L2 Decoder Pre-warm**: Keeps the active page playing while
///   pre-initializing immediate neighbors (`index + 1` and `index - 1` by
///   default) paused on their decoded first frame.
/// - **L1 Byte Prefetch**: Optionally prefetches head bytes for the next
///   [dataPrefetchAhead] items (default 4) sequentially after the active page
///   has initialized or begun playback, yielding bandwidth to the active video
///   and cancelling stale prefetch work immediately on page switch.
class _SavedItemPlaybackProgress {
  const _SavedItemPlaybackProgress({required this.position, this.duration});

  final Duration position;
  final Duration? duration;
}

class BrightonFeedPrewarmPool<T> extends ChangeNotifier {
  BrightonFeedPrewarmPool({
    required this.controllerBuilder,
    this.itemKeyBuilder,
    this.preloadAhead = 1,
    this.preloadBehind = 1,
    this.adaptivePreloadDirection = false,
    this.dataPrefetcher,
    this.dataPrefetchAhead = 4,
    this.dataPrefetchDelay = const Duration(milliseconds: 250),
    this.releaseNeighborsOnBackground = true,
    bool initialMuted = false,
  }) : assert(preloadAhead >= 0, 'preloadAhead must be non-negative'),
       assert(preloadBehind >= 0, 'preloadBehind must be non-negative'),
       assert(dataPrefetchAhead >= 0, 'dataPrefetchAhead must be non-negative'),
       _muted = initialMuted;

  final BrightonFeedPoolControllerBuilder<T> controllerBuilder;

  /// Optional stable identity extractor used to persist per-item playback
  /// progress across page switches within the current feed lifecycle.
  final Object? Function(T item)? itemKeyBuilder;
  final int preloadAhead;
  final int preloadBehind;

  /// When true and [preloadBehind] is 0 with [preloadAhead] > 0 (e.g. Android's
  /// 2-decoder budget), redirects the single prewarm slot behind the active
  /// index while the user is swiping backward so consecutive return swipes hit
  /// a warm decoder instead of cold-recreating every item.
  final bool adaptivePreloadDirection;
  final BrightonFeedDataPrefetcher<T>? dataPrefetcher;
  final int dataPrefetchAhead;
  final Duration dataPrefetchDelay;

  /// When true (default), non-active neighbor decoders are released on app
  /// backgrounding and lazily re-warmed when returning to foreground.
  final bool releaseNeighborsOnBackground;

  final Map<int, BrightonVideoController> _pool = {};
  final Map<int, VoidCallback> _listeners = {};
  final Map<Object, _SavedItemPlaybackProgress> _savedItemPositions = {};
  final Set<int> _prefetchedIndices = {};
  final Set<Future<void>> _inFlightDisposals = {};

  List<T> _items = const [];
  int _activeIndex = 0;
  bool _lastSwipeBackward = false;
  bool _muted;
  bool _foreground = true;
  bool _resumePlayingOnForeground = false;
  bool _recoveringFromBackground = false;
  Duration? _savedActivePosition;
  Duration? _savedActiveDuration;
  int? _savedActivePositionIndex;
  bool _degradedByMemoryPressure = false;
  int _memoryTrimCount = 0;
  bool _closed = false;
  Future<void>? _disposeTask;
  int _windowGeneration = 0;

  int _prefetchGeneration = 0;
  Timer? _prefetchDelayTimer;
  BrightonFeedPrefetchToken? _activePrefetchToken;
  int? _activePrefetchIndex;

  List<T> get items => _items;
  int get activeIndex => _activeIndex;
  bool get isMuted => _muted;
  bool get isForeground => _foreground;
  bool get isClosed => _closed;
  int get warmSlotCount => _closed ? 0 : _pool.length;
  bool get isMemoryDegraded => _degradedByMemoryPressure;
  int get memoryTrimCount => _memoryTrimCount;

  /// True while the active slot is rebuilding or re-initializing right after
  /// returning to foreground, allowing UI overlays to suppress brief spinner
  /// flashes while keeping real loading feedback for extended stalls.
  bool get isRecoveringFromBackground => !_closed && _recoveringFromBackground;

  /// Marks foreground recovery complete once the view has handed off to a
  /// verifiable rendered frame.
  void clearBackgroundRecovery() {
    if (_closed || !_recoveringFromBackground) return;
    _recoveringFromBackground = false;
    notifyListeners();
  }

  /// Non-zero restore target for the active slot (whether returning from
  /// another feed page or resuming from background).
  Duration? get activeRestoreTargetPosition {
    if (_closed || _savedActivePositionIndex != _activeIndex) return null;
    final pos = _savedActivePosition;
    if (pos == null || pos <= Duration.zero) return null;
    return pos;
  }

  /// Clears the transient active-slot restore target once the view has handed
  /// off to a verified frame at that target.
  void clearActiveRestoreTarget() {
    if (_closed || _savedActivePositionIndex != _activeIndex) return;
    _clearSavedActivePosition();
  }

  /// Returns the lightweight saved playback position for [index], if any.
  Duration? savedPositionAt(int index) {
    if (_closed || index < 0 || index >= _items.length) return null;
    final key = _itemKey(_items[index]);
    if (key == null) return null;
    return _savedItemPositions[key]?.position;
  }

  /// Saved playback position for the active slot while it is recreating after
  /// eviction or page return, so timeline bars stay anchored instead of jumping to 0.
  Duration? get pendingRestorePosition {
    if (_closed || _savedActivePositionIndex != _activeIndex) return null;
    final active = _pool[_activeIndex];
    if (active == null || !active.isInitialized) return _savedActivePosition;
    return null;
  }

  /// Saved duration paired with [pendingRestorePosition] during active slot
  /// recreation.
  Duration? get pendingRestoreDuration {
    if (_closed || _savedActivePositionIndex != _activeIndex) return null;
    final active = _pool[_activeIndex];
    if (active == null || active.duration == Duration.zero) {
      return _savedActiveDuration;
    }
    return null;
  }

  /// Indices whose L1 byte prefetch has completed for the current item list.
  Set<int> get prefetchedIndices => Set<int>.unmodifiable(_prefetchedIndices);

  /// Index currently being L1 byte-prefetched, if any.
  int? get activePrefetchIndex => _activePrefetchIndex;

  BrightonVideoController? get activeController =>
      _closed ? null : _pool[_activeIndex];

  BrightonVideoController? controllerAt(int index) =>
      _closed ? null : _pool[index];

  /// Replaces the feed items, releasing previous slots and activating [initialIndex].
  Future<void> setItems(List<T> items, {int initialIndex = 0}) async {
    if (_closed) return;
    _cancelDataPrefetch();
    _prefetchedIndices.clear();
    _savedItemPositions.clear();
    _clearSavedActivePosition();
    _lastSwipeBackward = false;
    await _disposeAllSlots();
    if (_closed) return;
    _items = List<T>.unmodifiable(items);
    if (_items.isEmpty) {
      _activeIndex = 0;
      notifyListeners();
      return;
    }
    activate(initialIndex.clamp(0, _items.length - 1));
  }

  /// Appends [more] items to the end of the feed without disturbing the active
  /// playback slot, immediately warming newly reachable neighbor slots and
  /// resuming L1 byte prefetch.
  void appendItems(List<T> more) {
    if (_closed || more.isEmpty) return;
    if (_items.isEmpty) {
      _items = List<T>.unmodifiable(more);
      activate(0);
      return;
    }
    _items = List<T>.unmodifiable([..._items, ...more]);
    for (var i = 1; i <= preloadAhead; i++) {
      if (_activeIndex + i < _items.length) {
        _ensureSlot(_activeIndex + i, shouldPlay: false);
      }
    }
    if (_activePrefetchToken == null && _prefetchDelayTimer == null) {
      _scheduleDataPrefetch(_activeIndex);
    }
    notifyListeners();
  }

  /// Moves the active window to [index], pausing neighbors, evicting out-of-range
  /// slots, playing [index], pre-warming adjacent slots, and scheduling L1 byte
  /// prefetch for upcoming items with active-page bandwidth priority.
  void activate(int index, {Duration? outgoingPositionOverride}) {
    if (_closed || _items.isEmpty) return;
    final clamped = index.clamp(0, _items.length - 1);
    final previousIndex = _activeIndex;
    if (clamped != previousIndex) {
      _lastSwipeBackward = clamped < previousIndex;
      // Record outgoing active item's playback position BEFORE pausing and
      // evicting controllers so returning to it resumes seamlessly.
      _recordItemPosition(
        previousIndex,
        overridePosition: outgoingPositionOverride,
      );
      _clearSavedActivePosition();
      _recoveringFromBackground = false;
    }
    _activeIndex = clamped;

    final savedReturn = _savedProgressAt(clamped);
    if (savedReturn != null && savedReturn.position > Duration.zero) {
      _savedActivePosition = savedReturn.position;
      _savedActiveDuration = savedReturn.duration;
      _savedActivePositionIndex = clamped;
    }

    // Immediately abort any stale L1 prefetch so the new active page gets full bandwidth.
    _cancelDataPrefetch();

    final effectiveAhead = _effectivePreloadAhead(clamped);
    final effectiveBehind = _effectivePreloadBehind(clamped);
    final keep = <int>{clamped};
    for (var i = 1; i <= effectiveAhead; i++) {
      if (clamped + i < _items.length) keep.add(clamped + i);
    }
    for (var i = 1; i <= effectiveBehind; i++) {
      if (clamped - i >= 0) keep.add(clamped - i);
    }

    // Pause non-active slots first and demote their shared-loader priority
    // so only one audio owner and one active Range stream exist.
    for (final entry in _pool.entries.toList()) {
      if (entry.key != clamped) {
        entry.value.setActivePlayback(false);
        unawaited(entry.value.pause());
      }
    }

    // Evict slots outside the bounded window and wait on all in-flight
    // disposals (including ones from earlier rapid swipes) so evicted
    // hardware decoders finish releasing before new ones initialize.
    for (final key in _pool.keys.toList()) {
      if (!keep.contains(key)) {
        _disposeSlot(key);
      }
    }
    final releaseFence = _currentReleaseFence();
    final generation = ++_windowGeneration;

    // Start active slot first, then warm ahead and behind slots paused on frame 0.
    // Neighbor initializations wait for both releaseFence and activeReadyGate
    // so they do not compete with the active slot for hardware decoders or bandwidth.
    final activeInit = _ensureSlot(
      clamped,
      shouldPlay: _foreground,
      restorePosition: savedReturn?.position,
      releaseFence: releaseFence,
      windowGeneration: generation,
    );
    final isIosMidVideoRestore =
        defaultTargetPlatform == TargetPlatform.iOS &&
        _foreground &&
        savedReturn != null &&
        savedReturn.position > Duration.zero;
    final activeReadyGate = isIosMidVideoRestore
        ? _waitForActiveStartupReady(
            clamped,
            activeInit,
            generation,
            waitForProgress: true,
          )
        : activeInit
              ?.timeout(const Duration(milliseconds: 600))
              .catchError((Object _) {});
    for (var i = 1; i <= effectiveAhead; i++) {
      final target = clamped + i;
      if (target < _items.length) {
        _ensureSlot(
          target,
          shouldPlay: false,
          nativeStartOnlyPosition: _neighborNativeStartPosition(target),
          releaseFence: releaseFence,
          afterGate: activeReadyGate,
          windowGeneration: generation,
        );
      }
    }
    for (var i = 1; i <= effectiveBehind; i++) {
      final target = clamped - i;
      if (target >= 0) {
        _ensureSlot(
          target,
          shouldPlay: false,
          restorePosition: _adaptiveBackwardNeighborRestorePosition(target),
          nativeStartOnlyPosition: _neighborNativeStartPosition(target),
          releaseFence: releaseFence,
          afterGate: activeReadyGate,
          windowGeneration: generation,
        );
      }
    }

    _scheduleDataPrefetch(clamped);
    notifyListeners();
  }

  /// Recreates and re-initializes the controller at [index] (e.g. after error).
  void retry(int index) {
    if (_closed || index < 0 || index >= _items.length) return;
    _prefetchedIndices.remove(index);
    _disposeSlot(index);
    final releaseFence = _currentReleaseFence();
    final generation = ++_windowGeneration;
    _ensureSlot(
      index,
      shouldPlay: index == _activeIndex && _foreground,
      releaseFence: releaseFence,
      windowGeneration: generation,
    );
    notifyListeners();
  }

  void setMuted(bool muted) {
    if (_closed || _muted == muted) return;
    _muted = muted;
    final volume = _muted ? 0.0 : 1.0;
    for (final controller in _pool.values) {
      if (!controller.isDisposed) {
        unawaited(controller.setVolume(volume));
      }
    }
    notifyListeners();
  }

  void toggleMute() => setMuted(!_muted);

  /// Suspends playback, cancels L1 prefetch, and optionally releases neighbor
  /// decoders on app background; restores active playback and prewarm slots on
  /// return to foreground.
  Object? _itemKey(T item) => itemKeyBuilder?.call(item) ?? item;

  _SavedItemPlaybackProgress? _savedProgressAt(int index) {
    if (index < 0 || index >= _items.length) return null;
    final key = _itemKey(_items[index]);
    if (key == null) return null;
    return _savedItemPositions[key];
  }

  bool _shouldPreloadBackward(int anchor) =>
      adaptivePreloadDirection &&
      preloadBehind == 0 &&
      preloadAhead > 0 &&
      _lastSwipeBackward &&
      anchor > 0;

  int _effectivePreloadAhead(int anchor) =>
      _shouldPreloadBackward(anchor) ? 0 : preloadAhead;

  int _effectivePreloadBehind(int anchor) =>
      _shouldPreloadBackward(anchor) ? preloadAhead : preloadBehind;

  /// Pre-seeks a newly created adaptive backward neighbor to its saved
  /// position so consecutive return swipes start directly from the saved frame.
  Duration? _adaptiveBackwardNeighborRestorePosition(int index) {
    if (!adaptivePreloadDirection || _pool.containsKey(index)) return null;
    final saved = _savedProgressAt(index)?.position;
    if (saved == null || saved <= Duration.zero) return null;
    return saved;
  }

  /// Returns a saved playback position to pre-seed a newly recreated iOS
  /// neighbor slot before native initialization, avoiding a missed native
  /// start-position seek on return swipes without touching Android or existing
  /// paused controllers.
  Duration? _neighborNativeStartPosition(int index) {
    if (defaultTargetPlatform != TargetPlatform.iOS) return null;
    if (_pool.containsKey(index)) return null;
    final saved = _savedProgressAt(index)?.position;
    if (saved == null || saved <= Duration.zero) return null;
    return saved;
  }

  void _recordItemPosition(int index, {Duration? overridePosition}) {
    if (index < 0 || index >= _items.length) return;
    final key = _itemKey(_items[index]);
    if (key == null) return;
    final controller = _pool[index];
    if (controller == null || controller.isDisposed) return;
    final pos = overridePosition != null && overridePosition > Duration.zero
        ? overridePosition
        : controller.position;
    if (pos > Duration.zero) {
      final dur = controller.duration > Duration.zero
          ? controller.duration
          : _savedItemPositions[key]?.duration;
      _savedItemPositions[key] = _SavedItemPlaybackProgress(
        position: pos,
        duration: dur,
      );
    } else if (controller.isInitialized && controller.isCompleted) {
      _savedItemPositions.remove(key);
    }
  }

  void _clearSavedActivePosition() {
    _savedActivePosition = null;
    _savedActiveDuration = null;
    _savedActivePositionIndex = null;
  }

  void _captureActivePosition() {
    _recordItemPosition(_activeIndex);
    final active = _pool[_activeIndex];
    if (active == null || active.isDisposed) return;
    final pos = active.position;
    if (pos > Duration.zero) {
      _savedActivePosition = pos;
      if (active.duration > Duration.zero) {
        _savedActiveDuration = active.duration;
      }
      _savedActivePositionIndex = _activeIndex;
    } else if (active.isInitialized &&
        _savedActivePositionIndex == _activeIndex) {
      _clearSavedActivePosition();
    }
  }

  void setForeground(bool foreground) {
    if (_closed || _foreground == foreground) return;
    _foreground = foreground;
    if (!foreground) {
      _cancelDataPrefetch();
      _recoveringFromBackground = false;
      // Cancel any pending delayed slot initializations while backgrounded.
      ++_windowGeneration;
      final active = activeController;
      _resumePlayingOnForeground =
          active != null &&
          !active.isDisposed &&
          (active.isPlayRequested || active.isPlaying);
      _captureActivePosition();
      for (final controller in _pool.values) {
        controller.setActivePlayback(false);
        unawaited(controller.pause());
      }
      if (releaseNeighborsOnBackground) {
        _evictNonActiveSlots();
      }
    } else {
      _degradedByMemoryPressure = false;
      final shouldResume = _resumePlayingOnForeground;
      _resumePlayingOnForeground = false;
      final savedForActive = _savedProgressAt(_activeIndex);
      final restorePosition = _savedActivePositionIndex == _activeIndex
          ? (_savedActivePosition ?? savedForActive?.position)
          : savedForActive?.position;
      if (restorePosition != null && restorePosition > Duration.zero) {
        _savedActivePosition = restorePosition;
        _savedActiveDuration ??= savedForActive?.duration;
        _savedActivePositionIndex = _activeIndex;
      }
      if (_items.isNotEmpty) {
        final existingActive = _pool[_activeIndex];
        _recoveringFromBackground =
            existingActive == null ||
            existingActive.isDisposed ||
            !existingActive.isInitialized ||
            existingActive.hasError;
        final releaseFence = _currentReleaseFence();
        final generation = ++_windowGeneration;
        Future<void>? activeTask;
        if (existingActive != null &&
            !existingActive.isDisposed &&
            existingActive.isInitialized &&
            !existingActive.hasError &&
            existingActive.isUsingLocalProxy) {
          // Check and recover the local proxy BEFORE seeking/playing on an
          // existing controller so seek+play never races with proxy reopen.
          existingActive.setActivePlayback(true);
          activeTask = () async {
            await existingActive.recoverAfterResume();
            if (_closed ||
                !_foreground ||
                generation != _windowGeneration ||
                !identical(_pool[_activeIndex], existingActive)) {
              return;
            }
            if (_muted && !existingActive.isMuted) {
              unawaited(existingActive.setVolume(0.0));
            } else if (!_muted && existingActive.isMuted) {
              unawaited(existingActive.setVolume(1.0));
            }
            if (restorePosition != null &&
                restorePosition > Duration.zero &&
                (existingActive.position - restorePosition).abs() >
                    const Duration(milliseconds: 500)) {
              await existingActive.seekTo(restorePosition);
            }
            if (_closed ||
                !_foreground ||
                generation != _windowGeneration ||
                !identical(_pool[_activeIndex], existingActive)) {
              return;
            }
            if (shouldResume) {
              await existingActive.play();
            } else {
              await existingActive.pause();
            }
          }().catchError((Object _) {});
          unawaited(activeTask);
        } else {
          activeTask = _ensureSlot(
            _activeIndex,
            shouldPlay: shouldResume,
            restorePosition: restorePosition,
            releaseFence: releaseFence,
            windowGeneration: generation,
          );
          final active = _pool[_activeIndex];
          if (active != null &&
              !active.isDisposed &&
              active.isUsingLocalProxy) {
            unawaited(active.recoverAfterResume());
          }
        }
        // A recreated or recovering active player still has to seek, apply its
        // play intent, and produce its first advancing frame. Yield decoder and
        // Range proxy bandwidth to it before restarting neighbor warmup.
        final activeReadyGate = _waitForActiveStartupReady(
          _activeIndex,
          activeTask,
          generation,
          waitForProgress: shouldResume,
        );
        final effectiveAhead = _effectivePreloadAhead(_activeIndex);
        final effectiveBehind = _effectivePreloadBehind(_activeIndex);
        for (var i = 1; i <= effectiveAhead; i++) {
          final target = _activeIndex + i;
          if (target < _items.length) {
            _ensureSlot(
              target,
              shouldPlay: false,
              nativeStartOnlyPosition: _neighborNativeStartPosition(target),
              releaseFence: releaseFence,
              afterGate: activeReadyGate,
              windowGeneration: generation,
            );
          }
        }
        for (var i = 1; i <= effectiveBehind; i++) {
          final target = _activeIndex - i;
          if (target >= 0) {
            _ensureSlot(
              target,
              shouldPlay: false,
              restorePosition: _adaptiveBackwardNeighborRestorePosition(target),
              nativeStartOnlyPosition: _neighborNativeStartPosition(target),
              releaseFence: releaseFence,
              afterGate: activeReadyGate,
              windowGeneration: generation,
            );
          }
        }
        _scheduleDataPrefetch(_activeIndex);
      }
    }
    notifyListeners();
  }

  static const Duration _iosProxyNeighborBufferHeadroom = Duration(seconds: 4);

  Duration _bufferedAhead(BrightonVideoController controller) {
    final pos = controller.position;
    var best = Duration.zero;
    for (final range in controller.buffered) {
      if (range.start <= pos + const Duration(milliseconds: 250) &&
          range.end > pos) {
        final ahead = range.end - pos;
        if (ahead > best) best = ahead;
      }
    }
    return best;
  }

  bool _hasHealthyIosProxyBuffer(BrightonVideoController controller) {
    if (defaultTargetPlatform != TargetPlatform.iOS ||
        !controller.isUsingLocalProxy) {
      return true;
    }
    var requiredAhead = _iosProxyNeighborBufferHeadroom;
    final duration = controller.duration;
    if (duration > Duration.zero) {
      final remaining = duration - controller.position;
      if (remaining <= const Duration(milliseconds: 500)) {
        return true;
      }
      final clamped = remaining - const Duration(milliseconds: 500);
      if (clamped < requiredAhead) requiredAhead = clamped;
    }
    return _bufferedAhead(controller) >= requiredAhead;
  }

  bool _hasFreshPlaybackProgress(
    BrightonVideoController controller, {
    required bool baselineProgress,
    required Duration baselinePosition,
  }) {
    if (!baselineProgress) return controller.hasPlaybackProgress;
    final pos = controller.position;
    final forwardAdvance = pos > baselinePosition;
    final loopedAdvance =
        controller.loop &&
        controller.duration > Duration.zero &&
        baselinePosition > Duration.zero &&
        pos < baselinePosition &&
        baselinePosition + const Duration(seconds: 2) >= controller.duration;
    return !controller.hasUnrenderedSeek &&
        controller.isPlaying &&
        !controller.isBuffering &&
        (forwardAdvance || loopedAdvance);
  }

  Future<void> _waitForActiveStartupReady(
    int anchorIndex,
    Future<void>? activeTask,
    int generation, {
    required bool waitForProgress,
  }) async {
    if (activeTask != null) {
      await activeTask.catchError((Object _) {});
    }
    if (!waitForProgress ||
        _closed ||
        !_foreground ||
        generation != _windowGeneration) {
      return;
    }
    final active = _pool[anchorIndex];
    if (active == null ||
        active.isDisposed ||
        active.hasError ||
        !active.isPlayRequested) {
      return;
    }
    final requireFreshAdvance = defaultTargetPlatform == TargetPlatform.iOS;
    if (!requireFreshAdvance && active.hasPlaybackProgress) {
      return;
    }
    final baselineProgress = active.hasPlaybackProgress;
    final baselinePosition = active.position;
    final completer = Completer<void>();
    void finish() {
      if (!completer.isCompleted) completer.complete();
    }

    void listener() {
      if (_closed ||
          !_foreground ||
          generation != _windowGeneration ||
          !identical(_pool[anchorIndex], active) ||
          active.isDisposed ||
          active.hasError ||
          !active.isPlayRequested ||
          (requireFreshAdvance
              ? (_hasFreshPlaybackProgress(
                      active,
                      baselineProgress: baselineProgress,
                      baselinePosition: baselinePosition,
                    ) &&
                    _hasHealthyIosProxyBuffer(active))
              : active.hasPlaybackProgress)) {
        finish();
      }
    }

    active.addListener(listener);
    final guardDelay = (requireFreshAdvance && active.isUsingLocalProxy)
        ? const Duration(milliseconds: 2500)
        : const Duration(milliseconds: 1500);
    final guardTimer = Timer(guardDelay, finish);
    try {
      await completer.future;
    } finally {
      guardTimer.cancel();
      if (!active.isDisposed) {
        active.removeListener(listener);
      }
    }
  }

  /// Responds to OS memory-pressure warnings by cancelling in-flight L1
  /// prefetch and disposing all non-active pre-warmed decoder slots.
  ///
  /// When [evictActiveWhenBackground] is true and the pool is currently in the
  /// background, the active decoder slot is also released and will be recreated
  /// cleanly on foreground return.
  void trimMemory({bool evictActiveWhenBackground = false}) {
    if (_closed) return;
    _cancelDataPrefetch();
    _degradedByMemoryPressure = true;
    _memoryTrimCount++;
    _evictNonActiveSlots();
    if (evictActiveWhenBackground && !_foreground) {
      _captureActivePosition();
      _disposeSlot(_activeIndex);
    }
    notifyListeners();
  }

  void _evictNonActiveSlots() {
    for (final key in _pool.keys.toList()) {
      if (key != _activeIndex) {
        _disposeSlot(key);
      }
    }
  }

  void _cancelDataPrefetch() {
    _prefetchGeneration++;
    _prefetchDelayTimer?.cancel();
    _prefetchDelayTimer = null;
    _activePrefetchToken?.cancel();
    _activePrefetchToken = null;
    _activePrefetchIndex = null;
  }

  void _scheduleDataPrefetch(int anchorIndex) {
    final prefetcher = dataPrefetcher;
    if (prefetcher == null ||
        dataPrefetchAhead <= 0 ||
        !_foreground ||
        _closed) {
      return;
    }
    final generation = ++_prefetchGeneration;
    final active = _pool[anchorIndex];
    final baselineProgress = active?.hasPlaybackProgress ?? false;
    final baselinePosition = active?.position ?? Duration.zero;
    _prefetchDelayTimer?.cancel();
    _prefetchDelayTimer = Timer(dataPrefetchDelay, () {
      _prefetchDelayTimer = null;
      if (_closed || !_foreground || generation != _prefetchGeneration) return;
      unawaited(
        _runDataPrefetchWindow(
          anchorIndex,
          generation,
          prefetcher,
          baselineProgress: baselineProgress,
          baselinePosition: baselinePosition,
        ),
      );
    });
  }

  Future<void> _waitForActivePriority(
    int anchorIndex,
    int generation, {
    required bool baselineProgress,
    required Duration baselinePosition,
  }) async {
    final active = _pool[anchorIndex];
    final requireProgress =
        defaultTargetPlatform == TargetPlatform.iOS &&
        _savedActivePositionIndex == anchorIndex &&
        (_savedActivePosition ?? Duration.zero) > Duration.zero &&
        active != null &&
        active.isPlayRequested;
    if (active == null ||
        active.isDisposed ||
        active.hasError ||
        (requireProgress
            ? (_hasFreshPlaybackProgress(
                    active,
                    baselineProgress: baselineProgress,
                    baselinePosition: baselinePosition,
                  ) &&
                  _hasHealthyIosProxyBuffer(active))
            : (active.hasPlaybackProgress || active.isInitialized))) {
      return;
    }

    final completer = Completer<void>();
    void finish() {
      if (!completer.isCompleted) completer.complete();
    }

    void listener() {
      if (_closed ||
          !_foreground ||
          generation != _prefetchGeneration ||
          !identical(_pool[anchorIndex], active) ||
          active.isDisposed ||
          active.hasError ||
          (requireProgress
              ? (!active.isPlayRequested ||
                    (_hasFreshPlaybackProgress(
                          active,
                          baselineProgress: baselineProgress,
                          baselinePosition: baselinePosition,
                        ) &&
                        _hasHealthyIosProxyBuffer(active)))
              : (active.hasPlaybackProgress || active.isInitialized))) {
        finish();
      }
    }

    if (requireProgress) {
      active.addListener(listener);
    } else {
      active.presentation.addListener(listener);
    }
    final guardTimer = Timer(const Duration(seconds: 3), finish);
    try {
      await completer.future;
    } finally {
      guardTimer.cancel();
      if (!active.isDisposed) {
        if (requireProgress) {
          active.removeListener(listener);
        } else {
          active.presentation.removeListener(listener);
        }
      }
    }
  }

  Future<void> _runDataPrefetchWindow(
    int anchorIndex,
    int generation,
    BrightonFeedDataPrefetcher<T> prefetcher, {
    required bool baselineProgress,
    required Duration baselinePosition,
  }) async {
    // Yield bandwidth to the active video until it initializes or starts playing.
    await _waitForActivePriority(
      anchorIndex,
      generation,
      baselineProgress: baselineProgress,
      baselinePosition: baselinePosition,
    );
    if (_closed || !_foreground || generation != _prefetchGeneration) return;

    final maxIndex = (anchorIndex + dataPrefetchAhead).clamp(
      0,
      _items.length - 1,
    );
    for (var i = anchorIndex + 1; i <= maxIndex; i++) {
      if (_closed || !_foreground || generation != _prefetchGeneration) return;
      if (_prefetchedIndices.contains(i)) continue;

      final token = BrightonFeedPrefetchToken();
      _activePrefetchToken = token;
      _activePrefetchIndex = i;
      try {
        await prefetcher(_items[i], token);
        if (!_closed &&
            _foreground &&
            generation == _prefetchGeneration &&
            !token.isCancelled) {
          _prefetchedIndices.add(i);
        }
      } catch (_) {
        // Ignore prefetch failures; actual playback will load directly.
      } finally {
        if (identical(_activePrefetchToken, token)) {
          _activePrefetchToken = null;
          _activePrefetchIndex = null;
        }
      }
    }
  }

  Future<void>? _currentReleaseFence() {
    if (_inFlightDisposals.isEmpty) return null;
    return Future.wait(_inFlightDisposals.toList(growable: false))
        .timeout(const Duration(milliseconds: 1200))
        .catchError((Object _) => const <void>[]);
  }

  Future<void>? _scheduleInitialize(
    int index,
    BrightonVideoController target, {
    Future<void>? releaseFence,
    Future<void>? afterGate,
    int? windowGeneration,
  }) {
    if (releaseFence == null && afterGate == null) {
      final initFuture = target.initialize().catchError((Object _) {});
      unawaited(initFuture);
      return initFuture;
    }
    final initFuture = () async {
      if (releaseFence != null) await releaseFence;
      if (afterGate != null) await afterGate;
      if (_closed ||
          target.isDisposed ||
          !identical(_pool[index], target) ||
          (windowGeneration != null && windowGeneration != _windowGeneration)) {
        return;
      }
      await target.initialize();
    }().catchError((Object _) {});
    unawaited(initFuture);
    return initFuture;
  }

  Future<void>? _ensureSlot(
    int index, {
    required bool shouldPlay,
    Duration? restorePosition,
    Duration? nativeStartOnlyPosition,
    Future<void>? releaseFence,
    Future<void>? afterGate,
    int? windowGeneration,
  }) {
    var controller = _pool[index];
    // Auto-recover active or play-targeted slots that errored or were disposed,
    // preserving the latest known playback position for recreation.
    if (controller != null &&
        (controller.isDisposed ||
            ((shouldPlay || index == _activeIndex) && controller.hasError))) {
      if (!controller.isDisposed && controller.position > Duration.zero) {
        restorePosition ??= controller.position;
      }
      _disposeSlot(index);
      releaseFence = _currentReleaseFence();
      controller = null;
    }
    final isActiveSlot = index == _activeIndex && _foreground;
    if (controller == null) {
      controller = controllerBuilder(_items[index], shouldPlay);
      controller.setActivePlayback(isActiveSlot);
      if (_muted) {
        unawaited(controller.setVolume(0.0));
      }
      final initialSeek =
          (restorePosition != null && restorePosition > Duration.zero)
          ? restorePosition
          : (nativeStartOnlyPosition != null &&
                nativeStartOnlyPosition > Duration.zero &&
                controller.isNativeStartPositionSupported)
          ? nativeStartOnlyPosition
          : null;
      if (initialSeek != null) {
        unawaited(controller.seekTo(initialSeek));
      }
      void listener() {
        if (_closed || !identical(_pool[index], controller)) return;
        if (index == _activeIndex &&
            _recoveringFromBackground &&
            (controller!.hasError ||
                (controller.isInitialized &&
                    (!controller.isPlayRequested ||
                        controller.hasPlaybackProgress)))) {
          _recoveringFromBackground = false;
        }
        notifyListeners();
      }

      _pool[index] = controller;
      _listeners[index] = listener;
      controller.presentation.addListener(listener);
      return _scheduleInitialize(
        index,
        controller,
        releaseFence: releaseFence,
        afterGate: afterGate,
        windowGeneration: windowGeneration,
      );
    } else {
      controller.setActivePlayback(isActiveSlot);
      if (_muted && !controller.isMuted) {
        unawaited(controller.setVolume(0.0));
      } else if (!_muted && controller.isMuted) {
        unawaited(controller.setVolume(1.0));
      }
      // When reusing a pre-warmed slot (e.g. warmed at 0:00) for a returning
      // item, seek to the saved position unless it is already at or natively
      // preparing that target.
      final alreadyAtOrTargetingRestore =
          restorePosition != null &&
          restorePosition > Duration.zero &&
          ((controller.position - restorePosition).abs() <=
                  const Duration(milliseconds: 500) ||
              (controller.pendingSeekTarget != null &&
                  (controller.pendingSeekTarget! - restorePosition).abs() <=
                      const Duration(milliseconds: 500)) ||
              (controller.nativeStartPositionApplied &&
                  controller.nativeStartPositionTarget != null &&
                  (controller.nativeStartPositionTarget! - restorePosition)
                          .abs() <=
                      const Duration(milliseconds: 500)));
      if (restorePosition != null &&
          restorePosition > Duration.zero &&
          !alreadyAtOrTargetingRestore) {
        unawaited(controller.seekTo(restorePosition));
      }
      if (shouldPlay && _foreground) {
        unawaited(controller.play());
      } else if (!shouldPlay) {
        unawaited(controller.pause());
      }
      // Guarantee initialization when a delayed prewarm slot is promoted to
      // active (or resumed from background) after an earlier windowGeneration
      // cancelled its pending init.
      if (!controller.isInitialized && !controller.hasError) {
        return _scheduleInitialize(
          index,
          controller,
          releaseFence: releaseFence,
          afterGate: afterGate,
          windowGeneration: windowGeneration,
        );
      }
      return null;
    }
  }

  Future<void> _disposeSlot(int index) {
    final controller = _pool.remove(index);
    final listener = _listeners.remove(index);
    if (controller == null) return Future<void>.value();
    if (listener != null) controller.presentation.removeListener(listener);
    late final Future<void> task;
    task = controller.close().catchError((Object _) {}).whenComplete(() {
      _inFlightDisposals.remove(task);
    });
    _inFlightDisposals.add(task);
    unawaited(task);
    return task;
  }

  Future<void> _disposeAllSlots() async {
    final controllers = _pool.values.toList();
    for (final entry in _listeners.entries) {
      _pool[entry.key]?.presentation.removeListener(entry.value);
    }
    _pool.clear();
    _listeners.clear();
    await Future.wait(
      controllers.map((c) => c.close().catchError((Object _) {})),
    );
  }

  Future<void> close({Duration timeout = const Duration(seconds: 12)}) async {
    if (!_closed) dispose();
    try {
      await _disposeTask?.timeout(timeout);
    } catch (_) {}
  }

  @override
  void dispose() {
    if (_closed) return;
    _closed = true;
    _cancelDataPrefetch();
    _savedItemPositions.clear();
    _clearSavedActivePosition();
    _disposeTask = _disposeAllSlots();
    super.dispose();
  }
}
