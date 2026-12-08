import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:video_player/video_player.dart';

import '../controller.dart';
import '../diagnostics.dart';
import '../frame_evidence.dart';
import '../ui/atoms/player_motion.dart';
import 'feed_prewarm_pool.dart';

class _PrewarmFeedPagePhysics extends PageScrollPhysics {
  const _PrewarmFeedPagePhysics({super.parent});

  @override
  _PrewarmFeedPagePhysics applyTo(ScrollPhysics? ancestor) =>
      _PrewarmFeedPagePhysics(parent: buildParent(ancestor));

  @override
  SpringDescription get spring =>
      SpringDescription.withDampingRatio(mass: 0.5, stiffness: 600, ratio: 1);
}

typedef BrightonPrewarmFeedOverlayBuilder<T> =
    Widget Function(
      BuildContext context,
      T item,
      int index,
      BrightonVideoController? controller,
      bool isActive,
    );

/// Stage identifier for segmented fast-swipe performance diagnostics emitted by
/// [BrightonPrewarmFeedView.onPerfEvent].
enum BrightonFeedPerfStage { swipeCommit, snapshotCapture, firstFrameReveal }

/// Lightweight segmented timing sample separating gesture-to-commit, Flutter
/// build/raster frame cost, snapshot readback (`toImage` / `toByteData`), and
/// native first-frame reveal.
class BrightonFeedPerfEvent {
  const BrightonFeedPerfEvent({
    required this.stage,
    required this.index,
    this.fromIndex,
    this.dragToCandidateMs,
    this.dragToCommitMs,
    this.candidateToCommitMs,
    this.toImageMs,
    this.queryPosMs,
    this.qualityReadMs,
    this.toByteDataMs,
    this.commitToRevealMs,
    this.frameCount,
    this.jankFrameCount,
    this.maxBuildMs,
    this.maxRasterMs,
    this.detail,
  });

  final BrightonFeedPerfStage stage;
  final int index;
  final int? fromIndex;
  final int? dragToCandidateMs;
  final int? dragToCommitMs;
  final int? candidateToCommitMs;
  final int? toImageMs;
  final int? queryPosMs;
  final int? qualityReadMs;
  final int? toByteDataMs;
  final int? commitToRevealMs;
  final int? frameCount;
  final int? jankFrameCount;
  final double? maxBuildMs;
  final double? maxRasterMs;
  final String? detail;

  String formatLogLine() {
    switch (stage) {
      case BrightonFeedPerfStage.swipeCommit:
        return '[BrightonFeedPerf] stage=swipeCommit '
            'from=${fromIndex ?? -1} to=$index '
            'dragToCandMs=${dragToCandidateMs ?? -1} '
            'dragToCommitMs=${dragToCommitMs ?? -1} '
            'candToCommitMs=${candidateToCommitMs ?? -1} '
            'frames=${frameCount ?? 0} jank=${jankFrameCount ?? 0} '
            'maxBuildMs=${(maxBuildMs ?? 0).toStringAsFixed(1)} '
            'maxRasterMs=${(maxRasterMs ?? 0).toStringAsFixed(1)}';
      case BrightonFeedPerfStage.snapshotCapture:
        return '[BrightonFeedPerf] stage=snapshotCapture '
            'index=$index '
            'toImageMs=${toImageMs ?? -1} '
            'queryPosMs=${queryPosMs ?? -1} '
            'qualityReadMs=${qualityReadMs ?? -1} '
            'toByteDataMs=${toByteDataMs ?? -1} '
            'detail=${detail ?? '-'}';
      case BrightonFeedPerfStage.firstFrameReveal:
        return '[BrightonFeedPerf] stage=firstFrameReveal '
            'index=$index '
            'commitToRevealMs=${commitToRevealMs ?? -1} '
            'detail=${detail ?? '-'}';
    }
  }
}

/// Exposes the current feed page's visible frame handoff state to overlays
/// (e.g. seek bars and loading spinners) so normal playback progress only
/// shows mid-video time when a real mid-video snapshot or rendered frame is
/// actually on screen.
class BrightonFeedPageVisualState extends InheritedWidget {
  const BrightonFeedPageVisualState({
    super.key,
    required this.hasMatchingSnapshot,
    required this.snapshotPosition,
    required this.isWaitingForTargetFrame,
    required this.restoreTargetPosition,
    required super.child,
  });

  /// True when a captured real frame snapshot of this item is currently visible.
  final bool hasMatchingSnapshot;

  /// Playback timestamp of the visible snapshot, or null when no snapshot is shown.
  final Duration? snapshotPosition;

  /// True while the page is still waiting for its restored/first live frame.
  final bool isWaitingForTargetFrame;

  /// Restore target position requested for this page, if any.
  final Duration? restoreTargetPosition;

  static BrightonFeedPageVisualState? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<BrightonFeedPageVisualState>();

  @override
  bool updateShouldNotify(BrightonFeedPageVisualState oldWidget) =>
      hasMatchingSnapshot != oldWidget.hasMatchingSnapshot ||
      snapshotPosition != oldWidget.snapshotPosition ||
      isWaitingForTargetFrame != oldWidget.isWaitingForTargetFrame ||
      restoreTargetPosition != oldWidget.restoreTargetPosition;
}

/// Smart poster backdrop with gapless playback, optional bundled [posterAsset]
/// offline fallback, and a subtle dark gradient fallback when neither image is
/// available.
class BrightonFeedPosterBackdrop extends StatelessWidget {
  const BrightonFeedPosterBackdrop({
    super.key,
    required this.posterUrl,
    this.posterAsset,
    this.fit = BoxFit.contain,
    this.fallbackColors = const [Color(0xFF141720), Color(0xFF0A0B0F)],
  });

  final String? posterUrl;
  final String? posterAsset;
  final BoxFit fit;
  final List<Color> fallbackColors;

  Widget _fallback() => DecoratedBox(
    decoration: BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: fallbackColors,
      ),
    ),
  );

  Widget _assetOrFallback() {
    final asset = posterAsset;
    if (asset == null || asset.isEmpty) return _fallback();
    return Image.asset(
      asset,
      fit: fit,
      gaplessPlayback: true,
      frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
        if (wasSynchronouslyLoaded || frame != null) return child;
        return _fallback();
      },
      errorBuilder: (context, error, stackTrace) => _fallback(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final url = posterUrl;
    if (url == null || url.isEmpty) return _assetOrFallback();
    return Image.network(
      url,
      fit: fit,
      gaplessPlayback: true,
      loadingBuilder: (context, child, loadingProgress) {
        if (loadingProgress == null) return child;
        return _assetOrFallback();
      },
      errorBuilder: (context, error, stackTrace) => _assetOrFallback(),
    );
  }
}

/// Reusable Douyin / TikTok style vertical video feed view backed by
/// [BrightonFeedPrewarmPool].
///
/// Automatically pre-caches adjacent posters, renders pre-warmed first frames
/// underneath for seamless swipes, fades business overlays smoothly while
/// scrolling (like Douyin), supports damped pull-to-refresh and bottom
/// load-more / end-of-feed indicators, and handles app background/foreground
/// and memory pressure lifecycles.
class BrightonPrewarmFeedView<T> extends StatefulWidget {
  const BrightonPrewarmFeedView({
    super.key,
    required this.pool,
    required this.overlayBuilder,
    this.posterUrlBuilder,
    this.posterAssetBuilder,
    this.pageController,
    this.fit = BoxFit.contain,
    this.posterPrefetchAhead = 2,
    this.posterPrefetchBehind = 1,
    this.onPageChanged,
    this.emptyBuilder,
    this.onRefresh,
    this.onLoadMore,
    this.hasMore = false,
    this.loadMoreThreshold = 2,
    this.fadeOverlayWhileScrolling = true,
    this.fillLetterboxWhileScrolling = true,
    this.onScrollingChanged,
    this.onPullProgressChanged,
    this.onPerfEvent,
    this.refreshTriggerDistance = 72.0,
    this.pullToRefreshLabel = 'Pull to refresh',
    this.releaseToRefreshLabel = 'Release to refresh',
    this.refreshingLabel = 'Refreshing...',
    this.loadingMoreLabel = 'Loading more...',
    this.noMoreLabel = 'No more videos',
    @visibleForTesting this.snapshotCaptureOverride,
  });

  final BrightonFeedPrewarmPool<T> pool;
  final BrightonPrewarmFeedOverlayBuilder<T> overlayBuilder;
  final String? Function(T item)? posterUrlBuilder;
  final String? Function(T item)? posterAssetBuilder;
  final PageController? pageController;
  final BoxFit fit;
  final int posterPrefetchAhead;
  final int posterPrefetchBehind;
  final ValueChanged<int>? onPageChanged;
  final WidgetBuilder? emptyBuilder;

  /// Optional pull-to-refresh handler triggered when pulling down at page 0.
  final Future<void> Function()? onRefresh;

  /// Optional pagination handler triggered silently when within
  /// [loadMoreThreshold] pages of the end, or when pulling up at the tail.
  final Future<void> Function()? onLoadMore;

  /// Whether more pages can be loaded via [onLoadMore].
  final bool hasMore;

  /// Number of remaining items from the tail at which [onLoadMore] preloads.
  final int loadMoreThreshold;

  /// When true (default), [overlayBuilder] smoothly fades out while dragging
  /// or scrolling and fades back in once the page settles.
  final bool fadeOverlayWhileScrolling;

  /// When true (default) and [fit] is [BoxFit.contain], fills the top/bottom
  /// letterbox area with each page's own dimmed cover while scrolling so
  /// adjacent landscape videos do not flash a combined black band mid-swipe,
  /// then fades out once settled to preserve original framing.
  final bool fillLetterboxWhileScrolling;

  /// Called when scrolling starts (`true`) or settles (`false`).
  final ValueChanged<bool>? onScrollingChanged;

  /// Called with normalized top pull-to-refresh progress in `[0.0, 1.0]`.
  final ValueChanged<double>? onPullProgressChanged;

  /// Optional segmented performance telemetry callback (zero overhead when null).
  final ValueChanged<BrightonFeedPerfEvent>? onPerfEvent;

  final double refreshTriggerDistance;
  final String pullToRefreshLabel;
  final String releaseToRefreshLabel;
  final String refreshingLabel;
  final String loadingMoreLabel;
  final String noMoreLabel;

  @visibleForTesting
  final Future<ui.Image?> Function(int index)? snapshotCaptureOverride;

  @override
  State<BrightonPrewarmFeedView<T>> createState() =>
      _BrightonPrewarmFeedViewState<T>();
}

class _SnapshotQuality {
  const _SnapshotQuality({
    required this.usable,
    required this.nonDarkRatio,
    required this.meanLuma,
    this.ambientTopColor,
    this.ambientBottomColor,
  });

  static const _SnapshotQuality unusable = _SnapshotQuality(
    usable: false,
    nonDarkRatio: 0.0,
    meanLuma: 0.0,
  );

  final bool usable;
  final double nonDarkRatio;
  final double meanLuma;
  final Color? ambientTopColor;
  final Color? ambientBottomColor;
}

class _CachedItemSnapshot {
  _CachedItemSnapshot({
    required this.image,
    required this.index,
    required this.item,
    required this.capturedPosition,
    required this.capturedWhilePaused,
    required this.nonDarkRatio,
    required this.meanLuma,
    this.ambientTopColor,
    this.ambientBottomColor,
  });

  final ui.Image image;
  final int index;
  final Object item;
  final Duration capturedPosition;
  final bool capturedWhilePaused;
  final double nonDarkRatio;
  final double meanLuma;
  final Color? ambientTopColor;
  final Color? ambientBottomColor;
}

enum _SnapshotTrigger { proactive, outgoing, pausedScrub, background }

class _BrightonPrewarmFeedViewState<T> extends State<BrightonPrewarmFeedView<T>>
    with WidgetsBindingObserver {
  static const int _maxCachedSnapshots = 12;
  static const Duration _proactiveCaptureInterval = Duration(milliseconds: 600);

  PageController? _ownedPageController;
  final ValueNotifier<bool> _scrollingNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<double> _pullOffset = ValueNotifier<double>(0.0);
  final ValueNotifier<double> _tailPullOffset = ValueNotifier<double>(0.0);

  final Map<int, GlobalKey> _textureBoundaryKeys = <int, GlobalKey>{};
  final Map<Object, _CachedItemSnapshot> _itemSnapshots =
      <Object, _CachedItemSnapshot>{};
  final Set<Object> _capturesInFlight = <Object>{};
  final Map<Object, int> _itemCaptureGeneration = <Object, int>{};
  int? _resumeHoldIndex;
  Object? _resumeHoldItem;
  int _settledPage = 0;
  int? _candidatePage;
  bool _isFingerDown = false;
  bool _hasActiveScroll = false;
  int _snapshotCaptureGeneration = 0;
  int _snapshotResetGeneration = 0;
  int _discardOffscreenCaptureThrough = 0;
  Timer? _proactiveSnapshotTimer;
  DateTime? _lastProactiveCaptureAt;
  BrightonVideoController? _observedActiveController;
  bool _lastObservedPlayRequested = false;
  Duration _lastObservedPosition = Duration.zero;

  bool _isRefreshing = false;
  bool _isLoadingMore = false;
  bool _showNoMoreHint = false;
  Timer? _noMoreHintTimer;
  Timer? _scrollSettleTimer;

  final Stopwatch _perfClock = Stopwatch()..start();
  bool _timingsCallbackRegistered = false;
  int? _swipeDragStartMs;
  int? _swipeCandidateMs;
  int? _swipeFromIndex;
  int _swipeFrameCount = 0;
  int _swipeJankFrames = 0;
  double _swipeMaxBuildMs = 0.0;
  double _swipeMaxRasterMs = 0.0;
  int? _pendingRevealIndex;
  int? _pendingRevealCommitMs;

  void _syncPerfTimingsCallback() {
    final want = widget.onPerfEvent != null;
    if (want == _timingsCallbackRegistered) return;
    if (want) {
      SchedulerBinding.instance.addTimingsCallback(_onFrameTimings);
      _timingsCallbackRegistered = true;
    } else {
      SchedulerBinding.instance.removeTimingsCallback(_onFrameTimings);
      _timingsCallbackRegistered = false;
    }
  }

  void _onFrameTimings(List<FrameTiming> timings) {
    if (!_hasActiveScroll && !_scrollingNotifier.value) return;
    for (final t in timings) {
      final buildMs = t.buildDuration.inMicroseconds / 1000.0;
      final rasterMs = t.rasterDuration.inMicroseconds / 1000.0;
      final totalMs = t.totalSpan.inMicroseconds / 1000.0;
      _swipeFrameCount++;
      if (buildMs > _swipeMaxBuildMs) _swipeMaxBuildMs = buildMs;
      if (rasterMs > _swipeMaxRasterMs) _swipeMaxRasterMs = rasterMs;
      if (buildMs > 12.0 || rasterMs > 12.0 || totalMs > 20.0) {
        _swipeJankFrames++;
      }
    }
  }

  void _resetSwipePerfWindow() {
    _swipeDragStartMs = null;
    _swipeCandidateMs = null;
    _swipeFromIndex = null;
    _swipeFrameCount = 0;
    _swipeJankFrames = 0;
    _swipeMaxBuildMs = 0.0;
    _swipeMaxRasterMs = 0.0;
  }

  void _emitPerf(BrightonFeedPerfEvent event) {
    widget.onPerfEvent?.call(event);
  }

  GlobalKey _boundaryKeyFor(int index) =>
      _textureBoundaryKeys.putIfAbsent(index, GlobalKey.new);

  static Color _dimAmbientColor(double r, double g, double b) {
    final luma = 0.299 * r + 0.587 * g + 0.114 * b;
    final dr = ((r * 0.55 + luma * 0.45) * 0.22).round().clamp(12, 54);
    final dg = ((g * 0.55 + luma * 0.45) * 0.22).round().clamp(12, 54);
    final db = ((b * 0.55 + luma * 0.45) * 0.22).round().clamp(14, 58);
    return Color.fromARGB(255, dr, dg, db);
  }

  static Future<_SnapshotQuality> _evaluateSnapshot(ui.Image image) async {
    if (image.width <= 0 || image.height <= 0) {
      return _SnapshotQuality.unusable;
    }
    try {
      final byteData = await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      if (byteData == null || byteData.lengthInBytes < 4) {
        return _SnapshotQuality.unusable;
      }
      final bytes = byteData.buffer.asUint8List(
        byteData.offsetInBytes,
        byteData.lengthInBytes,
      );
      final width = image.width;
      final height = image.height;
      const grid = 12;
      const halfGrid = grid ~/ 2;
      var sampled = 0;
      var opaqueCount = 0;
      var nonDarkCount = 0;
      var lumaSum = 0.0;
      var topCount = 0;
      var topR = 0.0;
      var topG = 0.0;
      var topB = 0.0;
      var bottomCount = 0;
      var bottomR = 0.0;
      var bottomG = 0.0;
      var bottomB = 0.0;
      for (var gy = 0; gy < grid; gy++) {
        final y = ((gy + 0.5) * height / grid).floor().clamp(0, height - 1);
        for (var gx = 0; gx < grid; gx++) {
          final x = ((gx + 0.5) * width / grid).floor().clamp(0, width - 1);
          final offset = (y * width + x) * 4;
          if (offset + 3 >= bytes.length) continue;
          sampled++;
          final r = bytes[offset];
          final g = bytes[offset + 1];
          final b = bytes[offset + 2];
          final a = bytes[offset + 3];
          if (a >= 16) {
            opaqueCount++;
            lumaSum += 0.299 * r + 0.587 * g + 0.114 * b;
            if (r > 12 || g > 12 || b > 12) {
              nonDarkCount++;
              if (gy < halfGrid) {
                topCount++;
                topR += r;
                topG += g;
                topB += b;
              } else {
                bottomCount++;
                bottomR += r;
                bottomG += g;
                bottomB += b;
              }
            }
          }
        }
      }
      if (sampled == 0) return _SnapshotQuality.unusable;
      // Reject transparent or near-black readbacks (e.g. paused Android
      // SurfaceTexture during inactive) so they never obscure the poster.
      final usable = opaqueCount * 4 >= sampled && nonDarkCount * 20 >= sampled;
      final nonDarkRatio = nonDarkCount / sampled;
      final meanLuma = opaqueCount > 0 ? lumaSum / opaqueCount : 0.0;
      Color? ambientTop;
      Color? ambientBottom;
      if (nonDarkCount > 0) {
        final meanR = (topR + bottomR) / nonDarkCount;
        final meanG = (topG + bottomG) / nonDarkCount;
        final meanB = (topB + bottomB) / nonDarkCount;
        ambientTop = topCount > 0
            ? _dimAmbientColor(
                topR / topCount,
                topG / topCount,
                topB / topCount,
              )
            : _dimAmbientColor(meanR, meanG, meanB);
        ambientBottom = bottomCount > 0
            ? _dimAmbientColor(
                bottomR / bottomCount,
                bottomG / bottomCount,
                bottomB / bottomCount,
              )
            : _dimAmbientColor(meanR, meanG, meanB);
      }
      return _SnapshotQuality(
        usable: usable,
        nonDarkRatio: nonDarkRatio,
        meanLuma: meanLuma,
        ambientTopColor: ambientTop,
        ambientBottomColor: ambientBottom,
      );
    } catch (_) {
      return _SnapshotQuality.unusable;
    }
  }

  ui.Image? _snapshotFor(
    int index,
    T item, {
    Duration? targetPosition,
    bool allowStalePlayingFallback = false,
    Duration maxPositionDelta = const Duration(seconds: 3),
  }) {
    if (item == null) return null;
    final entry = _itemSnapshots[item];
    if (entry == null || entry.index != index || entry.item != item) {
      return null;
    }
    if (!allowStalePlayingFallback &&
        targetPosition != null &&
        targetPosition > Duration.zero) {
      if (entry.capturedPosition == Duration.zero &&
          targetPosition >= const Duration(seconds: 2)) {
        return null;
      }
      if (entry.capturedPosition > Duration.zero &&
          (entry.capturedPosition - targetPosition).abs() > maxPositionDelta) {
        return null;
      }
    }
    return entry.image;
  }

  bool _hasExactPausedSnapshot(int index, T item, {Duration? targetPosition}) {
    if (item == null) return false;
    final entry = _itemSnapshots[item];
    if (entry == null ||
        entry.index != index ||
        entry.item != item ||
        !entry.capturedWhilePaused) {
      return false;
    }
    if (targetPosition != null && targetPosition > Duration.zero) {
      return (entry.capturedPosition - targetPosition).abs() <=
          const Duration(milliseconds: 250);
    }
    return true;
  }

  bool _storeSnapshot(
    int index,
    Object item,
    ui.Image image, {
    required Duration capturedPosition,
    required bool capturedWhilePaused,
    required _SnapshotQuality quality,
  }) {
    final existing = _itemSnapshots[item];
    if (existing != null &&
        !capturedWhilePaused &&
        existing.nonDarkRatio >= 0.25 &&
        existing.meanLuma >= 24.0 &&
        quality.nonDarkRatio < 0.12 &&
        quality.meanLuma < 18.0) {
      // Never let a borderline near-black texture readback overwrite an
      // existing clear snapshot of the same item.
      if (!identical(existing.image, image)) {
        image.dispose();
      }
      return false;
    }
    final previous = _itemSnapshots.remove(item);
    if (previous != null && !identical(previous.image, image)) {
      previous.image.dispose();
    }
    _itemSnapshots[item] = _CachedItemSnapshot(
      image: image,
      index: index,
      item: item,
      capturedPosition: capturedPosition,
      capturedWhilePaused: capturedWhilePaused,
      nonDarkRatio: quality.nonDarkRatio,
      meanLuma: quality.meanLuma,
      ambientTopColor: quality.ambientTopColor,
      ambientBottomColor: quality.ambientBottomColor,
    );
    while (_itemSnapshots.length > _maxCachedSnapshots) {
      Object? evictKey;
      for (final entry in _itemSnapshots.entries) {
        if (entry.value.index != widget.pool.activeIndex) {
          evictKey = entry.key;
          break;
        }
      }
      evictKey ??= _itemSnapshots.keys.first;
      _itemSnapshots.remove(evictKey)?.image.dispose();
    }
    return true;
  }

  void _pruneStaleSnapshots() {
    if (_itemSnapshots.isEmpty) return;
    final items = widget.pool.items;
    final staleKeys = <Object>[];
    for (final entry in _itemSnapshots.entries) {
      final snap = entry.value;
      final valid =
          snap.index >= 0 &&
          snap.index < items.length &&
          items[snap.index] == snap.item;
      if (!valid) staleKeys.add(entry.key);
    }
    for (final key in staleKeys) {
      _itemSnapshots.remove(key)?.image.dispose();
    }
  }

  void _disposeNonActiveSnapshots() {
    if (_itemSnapshots.isEmpty) return;
    final activeIndex = widget.pool.activeIndex;
    final items = widget.pool.items;
    final activeItem = activeIndex >= 0 && activeIndex < items.length
        ? items[activeIndex]
        : null;
    final dropKeys = <Object>[];
    for (final entry in _itemSnapshots.entries) {
      final snap = entry.value;
      if (activeItem == null ||
          snap.index != activeIndex ||
          snap.item != activeItem) {
        dropKeys.add(entry.key);
      }
    }
    for (final key in dropKeys) {
      _itemSnapshots.remove(key)?.image.dispose();
    }
  }

  void _disposeAllSnapshots() {
    ++_snapshotResetGeneration;
    ++_snapshotCaptureGeneration;
    _capturesInFlight.clear();
    _itemCaptureGeneration.clear();
    _proactiveSnapshotTimer?.cancel();
    _proactiveSnapshotTimer = null;
    for (final entry in _itemSnapshots.values) {
      entry.image.dispose();
    }
    _itemSnapshots.clear();
    _resumeHoldIndex = null;
    _resumeHoldItem = null;
  }

  void _clearResumeHold({bool notify = true}) {
    final hadHold = _resumeHoldIndex != null || _resumeHoldItem != null;
    _resumeHoldIndex = null;
    _resumeHoldItem = null;
    if (notify && hadHold && mounted) {
      setState(() {});
    }
  }

  void _detachActiveControllerObserver() {
    final prev = _observedActiveController;
    if (prev != null) {
      if (!prev.isDisposed) {
        prev.removeListener(_onActiveControllerChanged);
      }
      _observedActiveController = null;
    }
  }

  void _syncActiveControllerObserver() {
    final active = widget.pool.activeController;
    if (identical(active, _observedActiveController)) return;
    _detachActiveControllerObserver();
    _proactiveSnapshotTimer?.cancel();
    _proactiveSnapshotTimer = null;
    if (active == null || active.isDisposed) return;
    _observedActiveController = active;
    _lastObservedPlayRequested = active.isPlayRequested;
    _lastObservedPosition = active.position;
    active.addListener(_onActiveControllerChanged);
  }

  void _scheduleProactiveSnapshot(
    Duration delay, {
    required _SnapshotTrigger trigger,
  }) {
    if (!mounted || !widget.pool.isForeground) return;
    _proactiveSnapshotTimer?.cancel();
    _proactiveSnapshotTimer = Timer(delay, () {
      _proactiveSnapshotTimer = null;
      if (!mounted || !widget.pool.isForeground) return;
      unawaited(_captureActiveSnapshot(trigger: trigger));
    });
  }

  void _onActiveControllerChanged() {
    final active = _observedActiveController;
    if (!mounted ||
        active == null ||
        active.isDisposed ||
        !identical(active, widget.pool.activeController) ||
        !widget.pool.isForeground) {
      return;
    }
    final index = widget.pool.activeIndex;
    final items = widget.pool.items;
    if (index < 0 || index >= items.length) return;
    final item = items[index];
    final prevPlayRequested = _lastObservedPlayRequested;
    final prevPosition = _lastObservedPosition;
    _lastObservedPlayRequested = active.isPlayRequested;
    _lastObservedPosition = active.position;

    final holding =
        (_resumeHoldIndex == index && _resumeHoldItem == item) ||
        widget.pool.isRecoveringFromBackground;
    if (!active.isInitialized || active.hasError || holding) return;

    if (prevPlayRequested && !active.isPlayRequested) {
      // Capture immediately on the pause transition before the platform
      // SurfaceTexture stops updating, so the snapshot matches the exact
      // paused frame instead of an earlier playing checkpoint.
      _proactiveSnapshotTimer?.cancel();
      _proactiveSnapshotTimer = null;
      unawaited(_captureActiveSnapshot(trigger: _SnapshotTrigger.background));
      return;
    }
    if (!active.isPlayRequested && active.position != prevPosition) {
      // Refresh the paused snapshot once a paused scrub/seek settles.
      _scheduleProactiveSnapshot(
        const Duration(milliseconds: 120),
        trigger: _SnapshotTrigger.pausedScrub,
      );
      return;
    }
    if (active.isPlaying && active.hasPlaybackProgress) {
      final hasExisting = _snapshotFor(index, item) != null;
      final now = DateTime.now();
      final due =
          !hasExisting ||
          _lastProactiveCaptureAt == null ||
          now.difference(_lastProactiveCaptureAt!) >= _proactiveCaptureInterval;
      if (due &&
          _proactiveSnapshotTimer == null &&
          !_capturesInFlight.contains(item)) {
        _scheduleProactiveSnapshot(
          hasExisting
              ? const Duration(milliseconds: 150)
              : const Duration(milliseconds: 120),
          trigger: _SnapshotTrigger.proactive,
        );
      }
    }
  }

  Future<void> _captureActiveSnapshot({
    required _SnapshotTrigger trigger,
  }) async {
    final isBackgroundTrigger = trigger == _SnapshotTrigger.background;
    final pool = widget.pool;
    final index = pool.activeIndex;
    final items = pool.items;
    if (index < 0 || index >= items.length) return;
    final item = items[index];
    if (item == null) return;
    if (_capturesInFlight.contains(item) && !isBackgroundTrigger) return;
    final active = pool.activeController;
    if (active == null ||
        active.isDisposed ||
        !active.isInitialized ||
        active.hasError ||
        active.hasUnrenderedSeek ||
        (active.isPlayRequested && active.isBuffering)) {
      return;
    }
    if (!active.isPlayRequested &&
        _resumeHoldIndex == index &&
        _resumeHoldItem == item &&
        _hasExactPausedSnapshot(index, item)) {
      // Keep the already-verified exact paused snapshot instead of recapturing
      // a hidden, keyframe-snapped native texture on a subsequent backgrounding.
      return;
    }
    final resetGen = _snapshotResetGeneration;
    final captureGen = ++_snapshotCaptureGeneration;
    _itemCaptureGeneration[item] = captureGen;
    var capturedPosition = active.position;
    final capturedWhilePaused = !active.isPlayRequested;
    _capturesInFlight.add(item);
    ui.Image? image;
    final trackPerf = widget.onPerfEvent != null;
    final toImageStartMs = trackPerf ? _perfClock.elapsedMilliseconds : 0;
    try {
      if (widget.snapshotCaptureOverride != null) {
        image = await widget.snapshotCaptureOverride!(index);
      } else {
        final boundary =
            _textureBoundaryKeys[index]?.currentContext?.findRenderObject()
                as RenderRepaintBoundary?;
        if (boundary == null || !boundary.hasSize || boundary.size.isEmpty) {
          return;
        }
        image = await boundary.toImage(pixelRatio: 1.0);
      }
      final toImageEndMs = trackPerf ? _perfClock.elapsedMilliseconds : 0;
      if (image == null) return;
      final queryPosStartMs = trackPerf ? _perfClock.elapsedMilliseconds : 0;
      if (!isBackgroundTrigger && !capturedWhilePaused && !active.isDisposed) {
        // Align a swipe snapshot with the native clock after texture readback.
        // A background capture must finish even as the player is suspended.
        final exactPos = await active.queryExactPosition();
        if (exactPos > capturedPosition) {
          capturedPosition = exactPos;
        }
      }
      final queryPosEndMs = trackPerf ? _perfClock.elapsedMilliseconds : 0;
      final quality = await _evaluateSnapshot(image);
      final toByteDataEndMs = trackPerf ? _perfClock.elapsedMilliseconds : 0;
      // Raster readback can finish after consecutive swipes commit another
      // page. Track generations per item so a newer capture on another page
      // never discards the valid in-flight snapshot of the outgoing item.
      final stillSameItem =
          quality.usable &&
          mounted &&
          resetGen == _snapshotResetGeneration &&
          _itemCaptureGeneration[item] == captureGen &&
          identical(widget.pool, pool) &&
          (pool.activeIndex == index ||
              (!isBackgroundTrigger &&
                  pool.isForeground &&
                  captureGen > _discardOffscreenCaptureThrough)) &&
          index < pool.items.length &&
          pool.items[index] == item;
      if (!stillSameItem) {
        if (trackPerf) {
          _emitPerf(
            BrightonFeedPerfEvent(
              stage: BrightonFeedPerfStage.snapshotCapture,
              index: index,
              toImageMs: toImageEndMs - toImageStartMs,
              queryPosMs: queryPosEndMs - queryPosStartMs,
              qualityReadMs: toByteDataEndMs - queryPosEndMs,
              toByteDataMs: toByteDataEndMs - toImageEndMs,
              detail:
                  '${quality.usable ? 'discarded' : 'unusable'} '
                  'trigger=${trigger.name}',
            ),
          );
        }
        image.dispose();
        return;
      }
      _lastProactiveCaptureAt = DateTime.now();
      final stored = _storeSnapshot(
        index,
        item,
        image,
        capturedPosition: capturedPosition,
        capturedWhilePaused: capturedWhilePaused,
        quality: quality,
      );
      if (trackPerf) {
        _emitPerf(
          BrightonFeedPerfEvent(
            stage: BrightonFeedPerfStage.snapshotCapture,
            index: index,
            toImageMs: toImageEndMs - toImageStartMs,
            queryPosMs: queryPosEndMs - queryPosStartMs,
            qualityReadMs: toByteDataEndMs - queryPosEndMs,
            toByteDataMs: toByteDataEndMs - toImageEndMs,
            detail:
                '${stored ? (isBackgroundTrigger ? 'stored-bg' : 'stored') : 'kept-clear'} '
                'trigger=${trigger.name}',
          ),
        );
      }
      if (stored) setState(() {});
    } catch (_) {
      image?.dispose();
    } finally {
      if (_itemCaptureGeneration[item] == captureGen) {
        _capturesInFlight.remove(item);
      }
    }
  }

  void _captureOutgoingPageIfNeeded() {
    final pool = widget.pool;
    final index = pool.activeIndex;
    if (!pool.isForeground || index < 0 || index >= pool.items.length) return;
    final active = pool.activeController;
    if (active == null ||
        active.isDisposed ||
        !active.isInitialized ||
        active.hasError ||
        active.hasUnrenderedSeek ||
        (active.isPlayRequested && active.isBuffering)) {
      return;
    }
    if (_snapshotFor(
          index,
          pool.items[index],
          targetPosition: active.position,
          maxPositionDelta: const Duration(milliseconds: 180),
        ) !=
        null) {
      return;
    }
    unawaited(_captureActiveSnapshot(trigger: _SnapshotTrigger.outgoing));
  }

  PageController get _pageController =>
      widget.pageController ??
      (_ownedPageController ??= PageController(
        initialPage: widget.pool.activeIndex,
      ));

  @override
  void initState() {
    super.initState();
    _settledPage = widget.pool.activeIndex;
    WidgetsBinding.instance.addObserver(this);
    widget.pool.addListener(_onPoolChanged);
    _syncActiveControllerObserver();
    _syncPerfTimingsCallback();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _precacheAdjacentPosters(widget.pool.activeIndex);
        _maybePreloadMore(widget.pool.activeIndex);
      }
    });
  }

  @override
  void didUpdateWidget(covariant BrightonPrewarmFeedView<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncPerfTimingsCallback();
    if (!identical(oldWidget.pool, widget.pool)) {
      oldWidget.pool.removeListener(_onPoolChanged);
      widget.pool.addListener(_onPoolChanged);
      _detachActiveControllerObserver();
      _disposeAllSnapshots();
      _textureBoundaryKeys.clear();
      _settledPage = widget.pool.activeIndex;
      _candidatePage = null;
      _isFingerDown = false;
      _hasActiveScroll = false;
      _resetSwipePerfWindow();
      _syncActiveControllerObserver();
      _precacheAdjacentPosters(widget.pool.activeIndex);
    }
  }

  void _commitPageChange(int index) {
    final items = widget.pool.items;
    if (index < 0 || index >= items.length) return;
    final previousIndex = _swipeFromIndex ?? widget.pool.activeIndex;
    if (widget.onPerfEvent != null) {
      final nowMs = _perfClock.elapsedMilliseconds;
      final dragStartMs = _swipeDragStartMs;
      final candMs = _swipeCandidateMs;
      _emitPerf(
        BrightonFeedPerfEvent(
          stage: BrightonFeedPerfStage.swipeCommit,
          fromIndex: previousIndex,
          index: index,
          dragToCandidateMs: dragStartMs != null && candMs != null
              ? candMs - dragStartMs
              : null,
          dragToCommitMs: dragStartMs != null ? nowMs - dragStartMs : null,
          candidateToCommitMs: candMs != null ? nowMs - candMs : null,
          frameCount: _swipeFrameCount,
          jankFrameCount: _swipeJankFrames,
          maxBuildMs: _swipeMaxBuildMs,
          maxRasterMs: _swipeMaxRasterMs,
        ),
      );
      _pendingRevealIndex = index;
      _pendingRevealCommitMs = nowMs;
    }
    _resetSwipePerfWindow();
    _settledPage = index;
    _candidatePage = null;
    _proactiveSnapshotTimer?.cancel();
    _proactiveSnapshotTimer = null;
    if (_resumeHoldIndex != index) {
      _clearResumeHold(notify: false);
    }
    Duration? outgoingPositionOverride;
    final outgoingIndex = widget.pool.activeIndex;
    if (index != outgoingIndex &&
        outgoingIndex >= 0 &&
        outgoingIndex < items.length) {
      final outgoingItem = items[outgoingIndex];
      final outgoingController = widget.pool.activeController;
      final outgoingSnap = outgoingItem == null
          ? null
          : _itemSnapshots[outgoingItem];
      if (outgoingSnap != null &&
          outgoingSnap.index == outgoingIndex &&
          !outgoingSnap.capturedWhilePaused &&
          outgoingSnap.capturedPosition > Duration.zero &&
          outgoingController != null &&
          !outgoingController.isDisposed &&
          outgoingController.isPlayRequested &&
          !outgoingController.hasUnrenderedSeek &&
          !outgoingController.isBuffering) {
        final snapLead =
            outgoingSnap.capturedPosition - outgoingController.position;
        final snapLag =
            outgoingController.position - outgoingSnap.capturedPosition;
        if ((snapLead >= Duration.zero &&
                snapLead <= const Duration(milliseconds: 650)) ||
            (snapLag > Duration.zero &&
                snapLag <= const Duration(milliseconds: 550))) {
          // Prefer the native clock sampled at snapshot readback over the
          // last Dart poll or the position after the swipe has settled, while
          // rejecting pre-loop-wrap or pre-backward-scrub snapshots.
          outgoingPositionOverride = outgoingSnap.capturedPosition;
          // Keep these pixels paired with the saved position. Another readback
          // can finish after eviction, when the playback position is already fixed.
          if (_capturesInFlight.remove(outgoingItem)) {
            _itemCaptureGeneration.remove(outgoingItem);
          }
        }
      }
    }
    if (index != outgoingIndex && outgoingPositionOverride == null) {
      _captureOutgoingPageIfNeeded();
    }
    widget.pool.activate(
      index,
      outgoingPositionOverride: outgoingPositionOverride,
    );
    _syncActiveControllerObserver();
    final restoreTarget = widget.pool.activeRestoreTargetPosition;
    final hasUsableSnapshot =
        _snapshotFor(
          index,
          items[index],
          targetPosition: restoreTarget,
          allowStalePlayingFallback: true,
        ) !=
        null;
    if ((restoreTarget != null && restoreTarget > Duration.zero) ||
        hasUsableSnapshot) {
      _resumeHoldIndex = index;
      _resumeHoldItem = items[index];
    }
    _precacheAdjacentPosters(index);
    _maybePreloadMore(index);
    widget.onPageChanged?.call(index);
  }

  void _onPoolChanged() {
    _pruneStaleSnapshots();
    _syncActiveControllerObserver();
    final items = widget.pool.items;
    final activeIndex = widget.pool.activeIndex;
    if (!_hasActiveScroll) {
      _settledPage = activeIndex;
    }
    if (_resumeHoldIndex != null) {
      final sameItem =
          _resumeHoldIndex == activeIndex &&
          activeIndex >= 0 &&
          activeIndex < items.length &&
          items[activeIndex] == _resumeHoldItem;
      final activeHasError = widget.pool.activeController?.hasError ?? false;
      if (!sameItem || activeHasError) {
        _clearResumeHold(notify: false);
      }
    }
    if (mounted) setState(() {});
  }

  void _setScrolling(bool scrolling) {
    _scrollSettleTimer?.cancel();
    if (scrolling) {
      if (!_scrollingNotifier.value) {
        _scrollingNotifier.value = true;
        widget.onScrollingChanged?.call(true);
      }
      return;
    }
    // Brief settle delay prevents a flicker if a second fling starts immediately.
    _scrollSettleTimer = Timer(const Duration(milliseconds: 90), () {
      if (!mounted) return;
      if (_scrollingNotifier.value) {
        _scrollingNotifier.value = false;
        widget.onScrollingChanged?.call(false);
      }
    });
  }

  void _updatePullOffset(double next) {
    final clamped = next.clamp(0.0, widget.refreshTriggerDistance * 1.6);
    if ((_pullOffset.value - clamped).abs() < 0.25) return;
    _pullOffset.value = clamped;
    widget.onPullProgressChanged?.call(
      (clamped / widget.refreshTriggerDistance).clamp(0.0, 1.0),
    );
  }

  Future<void> _triggerRefresh() async {
    final onRefresh = widget.onRefresh;
    if (onRefresh == null || _isRefreshing) return;
    setState(() => _isRefreshing = true);
    _updatePullOffset(widget.refreshTriggerDistance);
    try {
      await onRefresh();
      if (mounted &&
          _pageController.hasClients &&
          widget.pool.items.isNotEmpty) {
        _pageController.jumpToPage(widget.pool.activeIndex);
      }
    } finally {
      if (mounted) {
        setState(() => _isRefreshing = false);
        _updatePullOffset(0.0);
      }
    }
  }

  void _maybePreloadMore(int currentIndex) {
    if (widget.onLoadMore == null || !widget.hasMore || _isLoadingMore) return;
    final remaining = widget.pool.items.length - 1 - currentIndex;
    if (remaining <= widget.loadMoreThreshold) {
      unawaited(_triggerLoadMore());
    }
  }

  Future<void> _triggerLoadMore() async {
    final onLoadMore = widget.onLoadMore;
    if (onLoadMore == null || !widget.hasMore || _isLoadingMore) return;
    setState(() => _isLoadingMore = true);
    try {
      await onLoadMore();
    } finally {
      if (mounted) {
        setState(() => _isLoadingMore = false);
        _tailPullOffset.value = 0.0;
      }
    }
  }

  void _flashNoMoreHint() {
    _noMoreHintTimer?.cancel();
    if (!_showNoMoreHint) setState(() => _showNoMoreHint = true);
    _noMoreHintTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _showNoMoreHint = false);
    });
  }

  bool _handleScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) {
      return false;
    }

    if (notification is ScrollStartNotification) {
      if (notification.dragDetails != null) {
        if (widget.onPerfEvent != null && _swipeDragStartMs == null) {
          _swipeDragStartMs = _perfClock.elapsedMilliseconds;
          _swipeFromIndex = widget.pool.activeIndex;
          _swipeFrameCount = 0;
          _swipeJankFrames = 0;
          _swipeMaxBuildMs = 0.0;
          _swipeMaxRasterMs = 0.0;
        }
        _isFingerDown = true;
        _hasActiveScroll = true;
        _captureOutgoingPageIfNeeded();
        _setScrolling(true);
      }
    } else if (notification is ScrollUpdateNotification) {
      _isFingerDown = notification.dragDetails != null;
      if (_isFingerDown) {
        _hasActiveScroll = true;
      }
      if (notification.dragDetails != null ||
          (notification.scrollDelta != null &&
              notification.scrollDelta!.abs() > 0.5)) {
        _setScrolling(true);
      }
      // iOS BouncingScrollPhysics reports negative pixels at the top and
      // pixels > maxScrollExtent at the tail.
      final pixels = notification.metrics.pixels;
      final maxExtent = notification.metrics.maxScrollExtent;
      if (widget.onRefresh != null && !_isRefreshing && pixels < 0) {
        _updatePullOffset(-pixels * 0.85);
      } else if (!_isRefreshing && _pullOffset.value > 0 && pixels >= 0) {
        _updatePullOffset(0.0);
      }
      if (pixels > maxExtent) {
        _tailPullOffset.value = ((pixels - maxExtent) * 0.85).clamp(0.0, 96.0);
      } else if (_tailPullOffset.value > 0) {
        _tailPullOffset.value = 0.0;
      }
    } else if (notification is OverscrollNotification) {
      // Android ClampingScrollPhysics reports OverscrollNotification instead of
      // negative/over-max pixels.
      if (notification.dragDetails != null) {
        _isFingerDown = true;
        _hasActiveScroll = true;
        _setScrolling(true);
        if (notification.overscroll < 0 &&
            widget.onRefresh != null &&
            !_isRefreshing &&
            widget.pool.activeIndex == 0) {
          _updatePullOffset(_pullOffset.value - notification.overscroll * 0.65);
        } else if (notification.overscroll > 0 &&
            widget.pool.activeIndex >= widget.pool.items.length - 1) {
          _tailPullOffset.value =
              (_tailPullOffset.value + notification.overscroll * 0.65).clamp(
                0.0,
                96.0,
              );
        }
      }
    } else if (notification is ScrollEndNotification) {
      _isFingerDown = false;
      final wasActiveScroll = _hasActiveScroll;
      _hasActiveScroll = false;
      _setScrolling(false);
      if (wasActiveScroll && widget.pool.items.isNotEmpty) {
        final maxIndex = widget.pool.items.length - 1;
        final settled =
            _pageController.hasClients && _pageController.page != null
            ? _pageController.page!.round().clamp(0, maxIndex)
            : (_candidatePage ?? _settledPage).clamp(0, maxIndex);
        _candidatePage = null;
        if (settled != _settledPage) {
          _commitPageChange(settled);
        }
      }
      if (widget.onRefresh != null && !_isRefreshing) {
        if (_pullOffset.value >= widget.refreshTriggerDistance) {
          unawaited(_triggerRefresh());
        } else if (_pullOffset.value > 0) {
          _updatePullOffset(0.0);
        }
      }
      if (_tailPullOffset.value >= 36.0) {
        if (widget.hasMore && widget.onLoadMore != null) {
          unawaited(_triggerLoadMore());
        } else if (widget.onLoadMore != null) {
          _flashNoMoreHint();
        }
      }
      if (!_isLoadingMore && _tailPullOffset.value > 0) {
        _tailPullOffset.value = 0.0;
      }
    }

    return false;
  }

  void _precacheAdjacentPosters(int centerIndex) {
    final urlBuilder = widget.posterUrlBuilder;
    final assetBuilder = widget.posterAssetBuilder;
    final items = widget.pool.items;
    if (!mounted ||
        (urlBuilder == null && assetBuilder == null) ||
        items.isEmpty) {
      return;
    }
    for (
      var offset = -widget.posterPrefetchBehind;
      offset <= widget.posterPrefetchAhead;
      offset++
    ) {
      final target = centerIndex + offset;
      if (target < 0 || target >= items.length) continue;
      final url = urlBuilder?.call(items[target]);
      if (url != null && url.isNotEmpty) {
        unawaited(
          precacheImage(NetworkImage(url), context).catchError((Object _) {}),
        );
      }
      final asset = assetBuilder?.call(items[target]);
      if (asset != null && asset.isNotEmpty) {
        unawaited(
          precacheImage(AssetImage(asset), context).catchError((Object _) {}),
        );
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      _proactiveSnapshotTimer?.cancel();
      _proactiveSnapshotTimer = null;
      if (!_isFingerDown &&
          _candidatePage != null &&
          _candidatePage != _settledPage) {
        _hasActiveScroll = false;
        _commitPageChange(_candidatePage!);
      }
      if (widget.pool.isForeground) {
        unawaited(_captureActiveSnapshot(trigger: _SnapshotTrigger.background));
      }
      widget.pool.setForeground(false);
    } else if (state == AppLifecycleState.resumed) {
      widget.pool.setForeground(true);
      _syncActiveControllerObserver();
      final index = widget.pool.activeIndex;
      final items = widget.pool.items;
      final active = widget.pool.activeController;
      final needsHold =
          widget.pool.isRecoveringFromBackground ||
          active == null ||
          !active.isInitialized ||
          active.isRecovering;
      if (needsHold && index >= 0 && index < items.length) {
        _resumeHoldIndex = index;
        _resumeHoldItem = items[index];
        if (mounted) setState(() {});
      }
    }
  }

  @override
  void didHaveMemoryPressure() {
    _discardOffscreenCaptureThrough = _snapshotCaptureGeneration;
    widget.pool.trimMemory(evictActiveWhenBackground: true);
    _disposeNonActiveSnapshots();
    PaintingBinding.instance.imageCache.clear();
  }

  @override
  void dispose() {
    if (_timingsCallbackRegistered) {
      SchedulerBinding.instance.removeTimingsCallback(_onFrameTimings);
      _timingsCallbackRegistered = false;
    }
    _detachActiveControllerObserver();
    _disposeAllSnapshots();
    _textureBoundaryKeys.clear();
    _noMoreHintTimer?.cancel();
    _scrollSettleTimer?.cancel();
    _scrollingNotifier.dispose();
    _pullOffset.dispose();
    _tailPullOffset.dispose();
    WidgetsBinding.instance.removeObserver(this);
    widget.pool.removeListener(_onPoolChanged);
    _ownedPageController?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final items = widget.pool.items;
    if (items.isEmpty) {
      return widget.emptyBuilder?.call(context) ??
          const ColoredBox(color: Colors.black);
    }

    final topInset = MediaQuery.viewPaddingOf(context).top;
    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;
    final isAtLastItem = widget.pool.activeIndex >= items.length - 1;

    return Stack(
      fit: StackFit.expand,
      children: [
        NotificationListener<ScrollNotification>(
          onNotification: _handleScrollNotification,
          child: PageView.builder(
            controller: _pageController,
            scrollDirection: Axis.vertical,
            allowImplicitScrolling: true,
            physics: const _PrewarmFeedPagePhysics(),
            itemCount: items.length,
            onPageChanged: (index) {
              if (_hasActiveScroll) {
                // Defer committing player switch while dragging/flinging so
                // short-drag bounce-backs never interrupt or evict the current page.
                if (widget.onPerfEvent != null && _swipeCandidateMs == null) {
                  _swipeCandidateMs = _perfClock.elapsedMilliseconds;
                }
                _candidatePage = index;
                return;
              }
              if (index != _settledPage || index != widget.pool.activeIndex) {
                _commitPageChange(index);
              }
            },
            itemBuilder: (context, index) {
              final item = items[index];
              final isActive = index == widget.pool.activeIndex;
              final controller = widget.pool.controllerAt(index);
              final posterUrl = widget.posterUrlBuilder?.call(item);
              final posterAsset = widget.posterAssetBuilder?.call(item);
              final restoreTarget = isActive
                  ? widget.pool.activeRestoreTargetPosition
                  : null;
              final savedPos = widget.pool.savedPositionAt(index);
              final allowStalePlayingFallback =
                  controller == null || controller.isPlayRequested;
              final cachedSnapshot = _snapshotFor(
                index,
                item,
                targetPosition: restoreTarget,
                allowStalePlayingFallback: allowStalePlayingFallback,
              );
              final cachedSnapshotPosition =
                  cachedSnapshot != null && item != null
                  ? _itemSnapshots[item]?.capturedPosition
                  : null;
              final surfaceReady =
                  controller != null &&
                  controller.isInitialized &&
                  !controller.hasError &&
                  (controller
                          .videoPlayerControllerOrNull
                          ?.value
                          .isInitialized ??
                      false);
              final hasResumeHold =
                  _resumeHoldIndex == index && _resumeHoldItem == item;
              final holdUntilFirstFrame =
                  isActive &&
                  (hasResumeHold ||
                      widget.pool.isRecoveringFromBackground ||
                      restoreTarget != null);
              final inactiveNeedsSnapshot =
                  !isActive &&
                  (controller == null ||
                      !surfaceReady ||
                      (savedPos != null &&
                          savedPos > Duration.zero &&
                          (controller.position - savedPos).abs() >
                              const Duration(milliseconds: 500)));
              final showCachedSnapshot =
                  cachedSnapshot != null &&
                  (holdUntilFirstFrame ||
                      !surfaceReady ||
                      inactiveNeedsSnapshot);
              final overlay = BrightonFeedPageVisualState(
                hasMatchingSnapshot: showCachedSnapshot,
                snapshotPosition: showCachedSnapshot
                    ? cachedSnapshotPosition
                    : null,
                isWaitingForTargetFrame: holdUntilFirstFrame,
                restoreTargetPosition: restoreTarget,
                child: Builder(
                  builder: (pageContext) => widget.overlayBuilder(
                    pageContext,
                    item,
                    index,
                    controller,
                    isActive,
                  ),
                ),
              );

              final hasPoster =
                  (posterUrl != null && posterUrl.isNotEmpty) ||
                  (posterAsset != null && posterAsset.isNotEmpty);
              final cachedEntry = item != null ? _itemSnapshots[item] : null;
              final hasValidEntry =
                  cachedEntry != null &&
                  cachedEntry.index == index &&
                  cachedEntry.item == item;
              final useIosLightweightAmbient =
                  defaultTargetPlatform == TargetPlatform.iOS;

              return ClipRect(
                key: ValueKey('brighton-prewarm-page-$index'),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (widget.fillLetterboxWhileScrolling &&
                        widget.fit == BoxFit.contain &&
                        (hasPoster || cachedSnapshot != null))
                      ValueListenableBuilder<bool>(
                        valueListenable: _scrollingNotifier,
                        builder: (context, scrolling, _) => IgnorePointer(
                          child: AnimatedSwitcher(
                            duration: const Duration(milliseconds: 140),
                            reverseDuration: const Duration(milliseconds: 320),
                            switchInCurve: Curves.easeOutCubic,
                            switchOutCurve: Curves.easeOutCubic,
                            child: scrolling
                                ? _ScrollAmbientBackdrop(
                                    key: ValueKey(
                                      'brighton-scroll-ambient-backdrop-$index',
                                    ),
                                    snapshot: cachedSnapshot,
                                    posterUrl: posterUrl,
                                    posterAsset: posterAsset,
                                    useLightweightGradient:
                                        useIosLightweightAmbient,
                                    ambientTopColor: hasValidEntry
                                        ? cachedEntry.ambientTopColor
                                        : null,
                                    ambientBottomColor: hasValidEntry
                                        ? cachedEntry.ambientBottomColor
                                        : null,
                                  )
                                : const SizedBox.shrink(
                                    key: ValueKey(
                                      'brighton-scroll-ambient-idle',
                                    ),
                                  ),
                          ),
                        ),
                      ),
                    BrightonFeedPosterBackdrop(
                      posterUrl: posterUrl,
                      posterAsset: posterAsset,
                      fit: widget.fit,
                    ),
                    if (showCachedSnapshot)
                      IgnorePointer(
                        child: RawImage(
                          key: ValueKey('brighton-resume-snapshot-$index'),
                          image: cachedSnapshot,
                          fit: BoxFit.fill,
                        ),
                      ),
                    if (controller != null)
                      _PrewarmedTextureLayer(
                        controller: controller,
                        fit: widget.fit,
                        isActive: isActive,
                        boundaryKey: _boundaryKeyFor(index),
                        holdUntilFirstFrame:
                            holdUntilFirstFrame ||
                            (!isActive && showCachedSnapshot),
                        hasCachedSnapshot: showCachedSnapshot,
                        hasPausedSnapshot:
                            cachedSnapshot != null &&
                            _hasExactPausedSnapshot(
                              index,
                              item,
                              targetPosition: restoreTarget,
                            ),
                        restoreTargetPosition: restoreTarget,
                        onFirstFrameRevealed: holdUntilFirstFrame
                            ? (revealPath) {
                                if (widget.onPerfEvent != null &&
                                    _pendingRevealIndex == index &&
                                    _pendingRevealCommitMs != null) {
                                  final nativeStartState =
                                      !controller.isNativeStartPositionSupported
                                      ? 'off'
                                      : controller.nativeStartPositionApplied
                                      ? 'on(applied:${controller.nativeStartPositionTarget?.inMilliseconds ?? 0}ms)'
                                      : controller.nativeStartPositionTarget !=
                                            null
                                      ? 'on(req:${controller.nativeStartPositionTarget!.inMilliseconds}ms)'
                                      : 'on(idle)';
                                  _emitPerf(
                                    BrightonFeedPerfEvent(
                                      stage: BrightonFeedPerfStage
                                          .firstFrameReveal,
                                      index: index,
                                      commitToRevealMs:
                                          _perfClock.elapsedMilliseconds -
                                          _pendingRevealCommitMs!,
                                      detail:
                                          '${restoreTarget != null ? 'restore=${restoreTarget.inMilliseconds}ms' : 'cold'} '
                                          'nativeStartPos=$nativeStartState '
                                          'reveal=$revealPath',
                                    ),
                                  );
                                  _pendingRevealIndex = null;
                                  _pendingRevealCommitMs = null;
                                }
                                _clearResumeHold();
                                widget.pool.clearBackgroundRecovery();
                                widget.pool.clearActiveRestoreTarget();
                              }
                            : null,
                      ),
                    if (widget.fadeOverlayWhileScrolling)
                      ValueListenableBuilder<bool>(
                        valueListenable: _scrollingNotifier,
                        child: overlay,
                        builder: (context, scrolling, child) => IgnorePointer(
                          ignoring: scrolling,
                          child: AnimatedOpacity(
                            opacity: scrolling ? 0.0 : 1.0,
                            duration: Duration(
                              milliseconds: scrolling ? 120 : 220,
                            ),
                            curve: Curves.easeOutCubic,
                            child: child,
                          ),
                        ),
                      )
                    else
                      overlay,
                  ],
                ),
              );
            },
          ),
        ),
        if (widget.onRefresh != null)
          ValueListenableBuilder<double>(
            valueListenable: _pullOffset,
            builder: (context, offset, _) {
              final visible = _isRefreshing || offset > 2.0;
              if (!visible) return const SizedBox.shrink();
              final progress = (offset / widget.refreshTriggerDistance).clamp(
                0.0,
                1.0,
              );
              final ready = progress >= 1.0;
              final label = _isRefreshing
                  ? widget.refreshingLabel
                  : (ready
                        ? widget.releaseToRefreshLabel
                        : widget.pullToRefreshLabel);
              return Positioned(
                top: topInset + 10 + (progress * 18.0),
                left: 0,
                right: 0,
                child: IgnorePointer(
                  child: Center(
                    child: AnimatedOpacity(
                      opacity: _isRefreshing ? 1.0 : progress.clamp(0.15, 1.0),
                      duration: const Duration(milliseconds: 120),
                      child: FrostedGlassPill(
                        borderRadius: 999,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 7,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox(
                              width: 14,
                              height: 14,
                              child: _isRefreshing
                                  ? const CircularProgressIndicator(
                                      strokeWidth: 2.0,
                                      color: Colors.white,
                                    )
                                  : Transform.rotate(
                                      angle: progress * math.pi,
                                      child: const Icon(
                                        Icons.arrow_downward_rounded,
                                        color: Colors.white,
                                        size: 14,
                                      ),
                                    ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              label,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        if (widget.onLoadMore != null)
          ValueListenableBuilder<double>(
            valueListenable: _tailPullOffset,
            builder: (context, tailOffset, _) {
              final showLoading =
                  _isLoadingMore && (isAtLastItem || tailOffset > 4.0);
              final showPullHint =
                  !_isLoadingMore && isAtLastItem && tailOffset > 8.0;
              final showEndHint =
                  !_isLoadingMore &&
                  !widget.hasMore &&
                  isAtLastItem &&
                  (_showNoMoreHint || tailOffset > 8.0);
              if (!showLoading && !showPullHint && !showEndHint) {
                return const SizedBox.shrink();
              }
              final showSpinner =
                  showLoading || (showPullHint && widget.hasMore);
              final label = showSpinner
                  ? widget.loadingMoreLabel
                  : widget.noMoreLabel;
              return Positioned(
                bottom: bottomInset + 42,
                left: 0,
                right: 0,
                child: IgnorePointer(
                  child: Center(
                    child: FrostedGlassPill(
                      borderRadius: 999,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 7,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (showSpinner) ...[
                            const SizedBox(
                              width: 13,
                              height: 13,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.0,
                                color: Colors.white,
                              ),
                            ),
                            const SizedBox(width: 8),
                          ],
                          Text(
                            label,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
      ],
    );
  }
}

class _ScrollAmbientBackdrop extends StatelessWidget {
  const _ScrollAmbientBackdrop({
    super.key,
    required this.snapshot,
    required this.posterUrl,
    required this.posterAsset,
    this.useLightweightGradient = false,
    this.ambientTopColor,
    this.ambientBottomColor,
  });

  static const Color _defaultTopColor = Color(0xFF161922);
  static const Color _defaultBottomColor = Color(0xFF0C0E14);

  final ui.Image? snapshot;
  final String? posterUrl;
  final String? posterAsset;
  final bool useLightweightGradient;
  final Color? ambientTopColor;
  final Color? ambientBottomColor;

  Widget _buildSource() {
    final image = snapshot;
    if (image != null) {
      // Scale past transparent letterbox bars baked into full-viewport contain
      // snapshots so the blurred wash matches the video's own live palette.
      return Transform.scale(
        scale: 2.6,
        child: RawImage(
          image: image,
          fit: BoxFit.cover,
          filterQuality: FilterQuality.low,
        ),
      );
    }
    final asset = posterAsset;
    if (asset != null && asset.isNotEmpty) {
      return Image.asset(
        asset,
        fit: BoxFit.cover,
        cacheWidth: 48,
        filterQuality: FilterQuality.low,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => const ColoredBox(color: Colors.black),
      );
    }
    final url = posterUrl;
    if (url != null && url.isNotEmpty) {
      return Image.network(
        url,
        fit: BoxFit.cover,
        cacheWidth: 48,
        filterQuality: FilterQuality.low,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => const ColoredBox(color: Colors.black),
      );
    }
    return const ColoredBox(color: Colors.black);
  }

  @override
  Widget build(BuildContext context) {
    if (useLightweightGradient) {
      final top = ambientTopColor ?? _defaultTopColor;
      final bottom = ambientBottomColor ?? _defaultBottomColor;
      return DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [top, bottom],
          ),
        ),
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        const ColoredBox(color: Colors.black),
        Opacity(
          opacity: 0.34,
          child: ImageFiltered(
            imageFilter: ui.ImageFilter.blur(
              sigmaX: 28,
              sigmaY: 28,
              tileMode: TileMode.clamp,
            ),
            child: _buildSource(),
          ),
        ),
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0x88000000), Color(0x40000000), Color(0x88000000)],
            ),
          ),
        ),
      ],
    );
  }
}

class _PrewarmedTextureLayer extends StatefulWidget {
  const _PrewarmedTextureLayer({
    required this.controller,
    required this.fit,
    this.isActive = false,
    this.boundaryKey,
    this.holdUntilFirstFrame = false,
    this.hasCachedSnapshot = false,
    this.hasPausedSnapshot = false,
    this.restoreTargetPosition,
    this.onFirstFrameRevealed,
  });

  final BrightonVideoController controller;
  final BoxFit fit;
  final bool isActive;
  final GlobalKey? boundaryKey;
  final bool holdUntilFirstFrame;
  final bool hasCachedSnapshot;
  final bool hasPausedSnapshot;
  final Duration? restoreTargetPosition;
  final ValueChanged<String>? onFirstFrameRevealed;

  @override
  State<_PrewarmedTextureLayer> createState() => _PrewarmedTextureLayerState();
}

class _PrewarmedTextureLayerState extends State<_PrewarmedTextureLayer> {
  Timer? _pausedSettleTimer;
  bool _pausedFrameSettled = false;
  bool _nativeFrameObserved = false;
  bool _revealedNotified = false;
  VideoPlayerController? _playingTextureReady;
  bool _userSeekedWhilePaused = false;
  Duration? _userSeekTarget;
  StreamSubscription<BrightonOutputFrame>? _frameSub;
  StreamSubscription<BrightonPlaybackEvent>? _eventSub;

  static const Duration _targetTolerance = Duration(milliseconds: 500);

  Duration? get _effectiveRestoreTarget {
    if (_userSeekedWhilePaused) {
      final seekTarget = _userSeekTarget;
      return seekTarget != null && seekTarget > Duration.zero
          ? seekTarget
          : null;
    }
    final explicit = widget.restoreTargetPosition;
    if (explicit != null && explicit > Duration.zero) return explicit;
    final controller = widget.controller;
    if (widget.holdUntilFirstFrame &&
        !controller.isPlayRequested &&
        controller.position > Duration.zero) {
      return controller.position;
    }
    return null;
  }

  bool _matchesRestoreTarget(BrightonOutputFrame frame) {
    final isTimedFrame =
        frame.evidence == BrightonFrameEvidence.aboutToRender ||
        frame.evidence == BrightonFrameEvidence.textureBufferProvided;
    final target = _effectiveRestoreTarget;
    if (target != null && target > Duration.zero) {
      // Never accept a PTS-less frame-0 renderedFirstFrame callback as proof
      // that a seeked/restored target frame is on screen.
      if (!isTimedFrame || frame.pts == null) {
        return false;
      }
      return (frame.pts! - target).abs() <= _targetTolerance ||
          (widget.controller.isPlayRequested &&
              frame.pts! >= target - _targetTolerance);
    }
    return frame.evidence == BrightonFrameEvidence.renderedFirstFrame ||
        isTimedFrame;
  }

  @override
  void initState() {
    super.initState();
    _syncFrameEvidenceBinding(previousController: null);
    _syncControllerEventSubscription();
  }

  @override
  void didUpdateWidget(covariant _PrewarmedTextureLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final controllerChanged = !identical(
      oldWidget.controller,
      widget.controller,
    );
    final holdChanged =
        oldWidget.holdUntilFirstFrame != widget.holdUntilFirstFrame;
    final targetChanged =
        oldWidget.restoreTargetPosition != widget.restoreTargetPosition;
    if (controllerChanged || holdChanged || targetChanged) {
      _pausedSettleTimer?.cancel();
      _pausedSettleTimer = null;
      _pausedFrameSettled = false;
      _nativeFrameObserved = false;
      _revealedNotified = false;
      _playingTextureReady = null;
      _userSeekedWhilePaused = false;
      _userSeekTarget = null;
    }
    if (controllerChanged || oldWidget.isActive != widget.isActive) {
      _syncFrameEvidenceBinding(
        previousController: controllerChanged ? oldWidget.controller : null,
      );
    } else if (targetChanged) {
      final existing = widget.controller.lastOutputFrame;
      if (existing != null && _matchesRestoreTarget(existing)) {
        _nativeFrameObserved = true;
      }
    }
    if (controllerChanged) {
      _syncControllerEventSubscription();
    }
  }

  void _syncControllerEventSubscription() {
    unawaited(_eventSub?.cancel());
    _eventSub = null;
    final controller = widget.controller;
    if (controller.isDisposed) return;
    _eventSub = controller.events.listen((event) {
      if (!mounted || !identical(widget.controller, controller)) return;
      if (event.type != BrightonPlaybackEventType.seekRequested) return;
      _playingTextureReady = null;
      if (widget.holdUntilFirstFrame &&
          !controller.isPlayRequested &&
          widget.hasPausedSnapshot) {
        // User explicitly scrubbed while paused: release the frozen snapshot
        // lock and wait for the newly seeked frame to render.
        _pausedSettleTimer?.cancel();
        _pausedSettleTimer = null;
        setState(() {
          _userSeekedWhilePaused = true;
          _userSeekTarget = event.position;
          _nativeFrameObserved = false;
          _pausedFrameSettled = false;
        });
      }
    });
  }

  void _syncFrameEvidenceBinding({
    required BrightonVideoController? previousController,
  }) {
    if (previousController != null && !previousController.isDisposed) {
      previousController.setFrameOutputActive(false);
    }
    unawaited(_frameSub?.cancel());
    _frameSub = null;
    final controller = widget.controller;
    if (controller.isDisposed || controller.frameBinding == null) return;
    controller.setFrameOutputActive(widget.isActive);
    if (!widget.isActive) return;
    final existing = controller.lastOutputFrame;
    if (existing != null && _matchesRestoreTarget(existing)) {
      _nativeFrameObserved = true;
    }
    _frameSub = controller.outputFrames.listen((frame) {
      if (!mounted) return;
      if (_matchesRestoreTarget(frame) && !_nativeFrameObserved) {
        _pausedSettleTimer?.cancel();
        _pausedSettleTimer = null;
        setState(() => _nativeFrameObserved = true);
      }
    });
  }

  void _ensurePausedSettleTimer(Duration delay) {
    if (_pausedFrameSettled || _pausedSettleTimer != null) return;
    // Give the platform texture enough time to commit the seeked paused
    // keyframe before swapping over the held snapshot/poster.
    _pausedSettleTimer = Timer(delay, () {
      _pausedSettleTimer = null;
      if (mounted) setState(() => _pausedFrameSettled = true);
    });
  }

  @override
  void dispose() {
    _pausedSettleTimer?.cancel();
    unawaited(_frameSub?.cancel());
    unawaited(_eventSub?.cancel());
    if (!widget.controller.isDisposed &&
        widget.controller.frameBinding != null) {
      widget.controller.setFrameOutputActive(false);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    return AnimatedBuilder(
      animation: widget.holdUntilFirstFrame
          ? controller
          : controller.presentation,
      builder: (context, _) {
        final vp = controller.videoPlayerControllerOrNull;
        final surfaceReady =
            vp != null && vp.value.isInitialized && !controller.hasError;
        final isPausedRestore =
            widget.holdUntilFirstFrame && !controller.isPlayRequested;
        final preservePausedSnapshot =
            isPausedRestore &&
            widget.hasPausedSnapshot &&
            !_userSeekedWhilePaused;
        final target = _effectiveRestoreTarget;
        final hasTarget = target != null && target > Duration.zero;
        final positionAtTarget =
            !hasTarget ||
            (vp != null &&
                ((vp.value.position - target).abs() <= _targetTolerance ||
                    (controller.isPlayRequested &&
                        vp.value.position >= target - _targetTolerance)));
        final bool canReveal;
        if (!surfaceReady) {
          canReveal = false;
        } else if (!widget.holdUntilFirstFrame) {
          canReveal = true;
        } else if (controller.isPlayRequested) {
          canReveal =
              identical(_playingTextureReady, vp) ||
              _nativeFrameObserved ||
              (controller.hasPlaybackProgress && positionAtTarget) ||
              // A restored loop can wrap before Flutter observes the target.
              // A completed restore and advancing clock refer to this player.
              (controller.loop &&
                  hasTarget &&
                  controller.hasAdvancedAfterRestore(target));
          if (canReveal) {
            _playingTextureReady = vp;
          }
        } else if (preservePausedSnapshot) {
          // Keep the exact paused snapshot on screen while paused so a
          // keyframe-snapped native seek (e.g. ~0.10s earlier) or settle timer
          // never visibly shifts the paused frame. Tapping play or actively
          // scrubbing clears this lock immediately.
          canReveal = false;
        } else if (controller.isBuffering || !positionAtTarget) {
          canReveal = false;
        } else if (_nativeFrameObserved) {
          canReveal = true;
        } else {
          _ensurePausedSettleTimer(
            controller.frameBinding != null
                ? const Duration(milliseconds: 450)
                : (hasTarget
                      ? const Duration(milliseconds: 240)
                      : const Duration(milliseconds: 90)),
          );
          canReveal = _pausedFrameSettled;
        }
        final size = vp?.value.size ?? Size.zero;
        final effectiveFit = controller.hasCustomVideoFit
            ? controller.videoFit
            : widget.fit;
        final immediateSnapshotHandoff =
            widget.holdUntilFirstFrame && widget.hasCachedSnapshot;
        final revealPath = _nativeFrameObserved
            ? 'native'
            : (isPausedRestore ? 'paused' : 'fallback');
        final revealDuration =
            !canReveal || isPausedRestore || immediateSnapshotHandoff
            ? Duration.zero
            : const Duration(milliseconds: 160);
        if (canReveal &&
            !_revealedNotified &&
            revealDuration == Duration.zero) {
          _revealedNotified = true;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted &&
                _revealedNotified &&
                identical(widget.controller, controller)) {
              widget.onFirstFrameRevealed?.call(revealPath);
            }
          });
        }
        return IgnorePointer(
          child: AnimatedOpacity(
            opacity: canReveal ? 1.0 : 0.0,
            // Cut immediately when handing off from a matching same-item
            // snapshot to avoid ~160ms of extra post-reveal freeze/drift.
            duration: revealDuration,
            curve: Curves.easeOutCubic,
            onEnd: () {
              if (canReveal && !_revealedNotified) {
                _revealedNotified = true;
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted &&
                      _revealedNotified &&
                      identical(widget.controller, controller)) {
                    widget.onFirstFrameRevealed?.call(revealPath);
                  }
                });
              }
            },
            child: !surfaceReady
                ? const SizedBox.shrink()
                : RepaintBoundary(
                    key: widget.boundaryKey,
                    child: ClipRect(
                      child: FittedBox(
                        fit: effectiveFit,
                        child: SizedBox(
                          width: size.width > 0 ? size.width : 1,
                          height: size.height > 0 ? size.height : 1,
                          child: VideoPlayer(vp),
                        ),
                      ),
                    ),
                  ),
          ),
        );
      },
    );
  }
}
