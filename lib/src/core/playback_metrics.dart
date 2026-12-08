import '../diagnostics.dart';

/// Immutable snapshot of runtime playback telemetry for a controller session.
class BrightonPlaybackMetrics {
  const BrightonPlaybackMetrics({
    this.initDuration,
    this.ttff,
    this.bufferStallCount = 0,
    this.totalBufferingDuration = Duration.zero,
    this.sessionDuration = Duration.zero,
    this.fallbackCount = 0,
    this.lastFallbackReason,
    this.seekCount = 0,
    this.errorCount = 0,
    this.route,
  });

  /// Time from initialization start until native `isInitialized` becomes true.
  final Duration? initDuration;

  /// Time to first observed playback progress (first frame advance).
  final Duration? ttff;

  /// Number of buffering stall episodes after initialization.
  final int bufferStallCount;

  /// Cumulative buffering time across the active playback session.
  final Duration totalBufferingDuration;

  /// Total elapsed time since the current initialization started.
  final Duration sessionDuration;

  /// Number of local-proxy-to-origin fallbacks triggered.
  final int fallbackCount;

  /// Privacy-safe reason classification for the most recent fallback.
  final BrightonFallbackReason? lastFallbackReason;

  /// Number of seek operations requested in this session.
  final int seekCount;

  /// Number of playback errors encountered in this session.
  final int errorCount;

  /// Active playback transport route (`proxy` or `direct`).
  final BrightonPlaybackRoute? route;

  /// Ratio of time spent buffering (`0.0` to `1.0`).
  double get bufferingRatio {
    final totalMs = sessionDuration.inMilliseconds;
    if (totalMs <= 0) return 0.0;
    return (totalBufferingDuration.inMilliseconds / totalMs).clamp(0.0, 1.0);
  }
}

/// Stateful collector for playback startup latency (TTFF), buffering stalls,
/// and route/fallback counters.
class BrightonPlaybackMetricsTracker {
  Duration? _initStartedAt;
  Duration? _initDuration;
  Duration? _ttff;
  int _bufferStallCount = 0;
  Duration _accumulatedBuffering = Duration.zero;
  Duration? _bufferingStartedAt;
  bool _readyObserved = false;
  int _fallbackCount = 0;
  BrightonFallbackReason? _lastFallbackReason;
  int _seekCount = 0;
  int _errorCount = 0;
  BrightonPlaybackRoute? _route;

  void onInitStarted(Duration now) {
    _initStartedAt = now;
    _initDuration = null;
    _ttff = null;
    _bufferStallCount = 0;
    _accumulatedBuffering = Duration.zero;
    _bufferingStartedAt = null;
    _readyObserved = false;
    _route = null;
  }

  void onRouteSelected(BrightonPlaybackRoute route) {
    _route = route;
  }

  void onNativeReady(Duration now, BrightonPlaybackRoute? route) {
    _readyObserved = true;
    if (route != null) _route = route;
    if (_initDuration == null && _initStartedAt != null) {
      final elapsed = now - _initStartedAt!;
      _initDuration = elapsed.isNegative ? Duration.zero : elapsed;
    }
  }

  void onFirstProgress(Duration now) {
    if (_ttff == null && _initStartedAt != null) {
      final elapsed = now - _initStartedAt!;
      _ttff = elapsed.isNegative ? Duration.zero : elapsed;
    }
  }

  void onBufferingChanged(bool isBuffering, Duration now) {
    if (isBuffering) {
      if (_bufferingStartedAt == null) {
        _bufferingStartedAt = now;
        if (_readyObserved) {
          _bufferStallCount++;
        }
      }
    } else if (_bufferingStartedAt != null) {
      final delta = now - _bufferingStartedAt!;
      if (!delta.isNegative) {
        _accumulatedBuffering += delta;
      }
      _bufferingStartedAt = null;
    }
  }

  void onFallbackStarted([BrightonFallbackReason? reason]) {
    _fallbackCount++;
    if (reason != null) _lastFallbackReason = reason;
  }

  void onSeekRequested() {
    _seekCount++;
  }

  void onError(Duration now) {
    _errorCount++;
    onBufferingChanged(false, now);
  }

  BrightonPlaybackMetrics snapshot(Duration now) {
    var buffering = _accumulatedBuffering;
    if (_bufferingStartedAt != null) {
      final active = now - _bufferingStartedAt!;
      if (!active.isNegative) buffering += active;
    }
    final session = _initStartedAt == null
        ? Duration.zero
        : (now - _initStartedAt!).isNegative
        ? Duration.zero
        : now - _initStartedAt!;
    return BrightonPlaybackMetrics(
      initDuration: _initDuration,
      ttff: _ttff,
      bufferStallCount: _bufferStallCount,
      totalBufferingDuration: buffering,
      sessionDuration: session,
      fallbackCount: _fallbackCount,
      lastFallbackReason: _lastFallbackReason,
      seekCount: _seekCount,
      errorCount: _errorCount,
      route: _route,
    );
  }
}
