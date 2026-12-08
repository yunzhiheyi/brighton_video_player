import 'dart:async';

import 'package:brighton_video_player_platform_interface/brighton_video_player_platform_interface.dart'
    show
        activeVideoPlayerSupportsStartPositionHeader,
        brightonStartPositionHeader;
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show BoxFit;
import 'package:video_player/video_player.dart';

import 'cache_adapter.dart';
import 'completion_aware_player.dart';
import 'core/frame_evidence_tracker.dart';
import 'core/hls_manifest_parser.dart';
import 'core/media_format.dart';
import 'core/native_player_factory.dart';
import 'core/playback_cache_coordinator.dart';
import 'core/playback_error_classifier.dart';
import 'core/playback_metrics.dart';
import 'core/playback_source_uri.dart';
import 'diagnostics.dart';
import 'error_redaction.dart';
import 'frame_evidence.dart';

export 'core/hls_manifest_parser.dart'
    show BrightonAudioTrack, BrightonQualityTrack;
export 'core/media_format.dart'
    show BrightonMediaFormat, BrightonMediaFormatCapabilities;
export 'core/native_player_factory.dart'
    show BrightonPlaybackStrategy, BrightonPlayerFactory;
export 'core/playback_cache_coordinator.dart' show BrightonVideoCacheState;
export 'core/playback_error_classifier.dart' show BrightonVideoErrorType;
export 'core/playback_metrics.dart' show BrightonPlaybackMetrics;

class BrightonVideoController extends ChangeNotifier {
  BrightonVideoController({
    required this.sourceUrl,
    this.autoPlay = false,
    this.loop = false,
    Map<String, String>? httpHeaders,
    this.customCacheId,
    this.mediaId,
    this.enableBackgroundCaching = false,
    this.playbackStrategy = BrightonPlaybackStrategy.auto,
    this.mediaFormat = BrightonMediaFormat.auto,
    VideoCacheAdapter? cacheAdapter,
    this.playerFactory,
    this.frameBinding,
    this.viewType,
    this.initializationTimeout = const Duration(seconds: 12),
    this.proxyTimeout = const Duration(seconds: 3),
    this.backgroundCacheDelay = const Duration(seconds: 2),
  }) : httpHeaders = httpHeaders == null ? null : Map.unmodifiable(httpHeaders),
       cacheAdapter = cacheAdapter ?? const DirectVideoCacheAdapter(),
       _requestedPlaying = autoPlay {
    _warnIfCleartextSensitiveHeaders(sourceUrl, this.httpHeaders);
  }

  static void _warnIfCleartextSensitiveHeaders(
    String sourceUrl,
    Map<String, String>? headers,
  ) {
    if (!kDebugMode || headers == null || headers.isEmpty) return;
    final uri = parsePlaybackSourceUri(sourceUrl);
    if (uri == null || uri.scheme.toLowerCase() != 'http') return;
    final host = uri.host.toLowerCase();
    if (host == 'localhost' ||
        host == '127.0.0.1' ||
        host == '::1' ||
        host == '[::1]') {
      return;
    }
    final hasSensitive = headers.keys.any(
      (k) => const {
        'authorization',
        'cookie',
        'proxy-authorization',
      }.contains(k.trim().toLowerCase()),
    );
    if (hasSensitive) {
      debugPrint(
        '[BrightonVideoController] Warning: sending sensitive HTTP headers over cleartext http:// to non-loopback host "$host".',
      );
    }
  }

  /// An HTTP(S) URL, a local file path/URI, a bundled Flutter asset path
  /// (`assets/...` or `asset:///...`), or an Android `content://` URI.
  final String sourceUrl;
  late final Uri? _sourceUri = parsePlaybackSourceUri(sourceUrl);
  final bool autoPlay;
  final bool loop;
  final Map<String, String>? httpHeaders;
  final String? customCacheId;

  /// Optional diagnostics-only media identifier attached to playback events
  /// and redacted fallback logs. Never appended to HTTP request headers.
  final String? mediaId;
  final bool enableBackgroundCaching;
  final BrightonPlaybackStrategy playbackStrategy;

  /// Explicit media format hint. Defaults to [BrightonMediaFormat.auto], which
  /// infers MP4, MOV, HLS (`.m3u8`), DASH (`.mpd`), WebM, or MKV from the URL.
  final BrightonMediaFormat mediaFormat;
  late final BrightonMediaFormat resolvedMediaFormat = resolveMediaFormat(
    sourceUrl,
    declared: mediaFormat,
  );
  final VideoCacheAdapter cacheAdapter;
  final BrightonPlayerFactory? playerFactory;
  final BrightonFrameBinding? frameBinding;

  /// Defaults to the official player's texture output, including on Android.
  /// Platform views remain available as an explicit, host-validated choice.
  final VideoViewType? viewType;
  final Duration initializationTimeout;
  final Duration proxyTimeout;
  final Duration backgroundCacheDelay;

  late final BrightonFrameEvidenceTracker _frameTracker =
      BrightonFrameEvidenceTracker(binding: frameBinding);
  late final BrightonPlaybackCacheCoordinator _cacheCoordinator =
      BrightonPlaybackCacheCoordinator(
        cacheAdapter: cacheAdapter,
        sourceUrl: sourceUrl,
        headers: _headers,
        isLocalSource: _isLocalSource,
        backgroundCacheDelay: backgroundCacheDelay,
        isDisposed: () => _disposed,
        onChanged: _notify,
      );
  final BrightonPlaybackMetricsTracker _metricsTracker =
      BrightonPlaybackMetricsTracker();

  VideoPlayerController? _vp;
  VoidCallback? _vpListener;
  final Set<VideoPlayerController> _ownedPlayers = {};
  final Set<Future<void>> _releaseTasks = {};
  Future<void>? _adapterRelease;
  Object? _releaseError;
  Future<void>? _closing;
  bool _disposed = false;
  int _generation = 0;
  Future<void>? _initializationFuture;
  Future<void>? _seekFuture;
  Future<void>? _resumeFuture;
  Future<void>? _recoveryFuture;
  Future<void>? _playIntentFuture;
  Duration? _pendingSeek;
  Duration? _activeSeekTarget;
  int? _pendingSeekOperationId;
  int? _activeSeekOperationId;
  Duration? _lastRestoredTarget;
  int? _lastRestoredOperationId;
  int _seekRevision = 0;
  final Stopwatch _clock = Stopwatch()..start();
  final StreamController<BrightonPlaybackEvent> _events =
      StreamController<BrightonPlaybackEvent>.broadcast();
  bool _progressReported = false;
  bool _hasUnrenderedSeek = false;
  Duration? _nativeStartPositionTarget;
  bool _nativeStartPositionApplied = false;
  Duration? _nativeStartPositionAnchor;
  final ChangeNotifier _presentation = ChangeNotifier();
  Timer? _notifyTimer;
  Duration _lastNotify = Duration.zero;
  static const _notifyInterval = Duration(milliseconds: 150);

  bool _initialized = false;
  bool _isRecovering = false;
  bool _didFallbackToOrigin = false;
  bool _didRetryProxyRuntimeError = false;
  bool _volumeChangedDuringReplacement = false;
  bool _speedChangedDuringReplacement = false;
  bool _requestedPlaying;
  VideoPlayerValue? _lastGoodValue;
  Duration _position = Duration.zero;
  Duration _renderedPosition = Duration.zero;
  Duration _duration = Duration.zero;
  List<DurationRange> _buffered = const [];
  bool _isFullscreen = false;
  double _volume = 1.0;
  double _lastNonZeroVolume = 1.0;
  double _playbackSpeed = 1.0;
  BoxFit? _videoFit;
  String? _errorMessage;
  BrightonVideoErrorType _errorType = BrightonVideoErrorType.unknown;
  Uri? _resolvedPlaybackUri;
  BrightonQualityTrack? _activeQualityTrack;
  BrightonAudioTrack? _activeAudioTrack;
  List<VideoTrack> _nativeVideoTracks = const [];

  BrightonQualityTrack? get activeQualityTrack => _activeQualityTrack;
  BrightonAudioTrack? get activeAudioTrack => _activeAudioTrack;
  bool get isNativeAudioTrackSelectionSupported =>
      _vp?.isAudioTrackSupportAvailable() == true;
  bool get isNativeVideoTrackSelectionSupported =>
      _vp?.isVideoTrackSupportAvailable() == true;
  BrightonOutputFrame? get lastOutputFrame => _frameTracker.lastOutputFrame;
  Stream<BrightonOutputFrame> get outputFrames => _frameTracker.outputFrames;

  /// Output attachment/lifecycle identity only. Does not assert OS visibility.
  void setFrameOutputActive(bool active) {
    _frameTracker.setOutputActive(
      active: active,
      isDisposed: _disposed,
      player: _vp,
      generation: _generation,
      seekRevision: _seekRevision,
      target: _pendingSeek ?? _activeSeekTarget ?? _lastRestoredTarget,
      operationId:
          _pendingSeekOperationId ??
          _activeSeekOperationId ??
          _lastRestoredOperationId,
    );
  }

  bool _isActivePlayback = true;

  /// Notifies shared-loader cache adapters whether this controller owns
  /// foreground active playback so paused neighbors yield loader slots.
  void setActivePlayback(bool active) {
    if (_disposed) return;
    _isActivePlayback = active;
    final adapter = cacheAdapter;
    if (adapter is VideoCachePriorityAdapter) {
      (adapter as VideoCachePriorityAdapter).setActivePlayback(active);
    }
  }

  bool get isDisposed => _disposed;

  /// State changes that affect chrome or surface selection, excluding periodic
  /// position/buffer updates. Existing controller listeners remain compatible.
  Listenable get presentation => _presentation;
  bool get hasPlaybackProgress => _progressReported;

  /// True when the active platform explicitly supports Brighton's native
  /// start-position header and this controller uses the default platform route.
  bool get isNativeStartPositionSupported =>
      playerFactory == null &&
      !_isLocalSource &&
      activeVideoPlayerSupportsStartPositionHeader();

  /// Start position passed to the native player during the latest creation,
  /// or null when native start-position preparation was not used.
  Duration? get nativeStartPositionTarget => _nativeStartPositionTarget;

  /// True when the native player prepared directly at [nativeStartPositionTarget]
  /// and skipped an extra post-initialize seek.
  bool get nativeStartPositionApplied => _nativeStartPositionApplied;

  /// True while a seek request is queued or executing natively.
  bool get isSeekInFlight => _pendingSeek != null || _activeSeekTarget != null;

  /// Pending or active seek target while a seek has not yet rendered.
  Duration? get pendingSeekTarget =>
      _pendingSeek ??
      _activeSeekTarget ??
      (_hasUnrenderedSeek ? _lastRestoredTarget : null);

  /// True after [seekTo] until the player finishes seeking and renders or
  /// settles out of buffering, so snapshot callers never stamp an old pre-seek
  /// surface frame with the new target position.
  bool get hasUnrenderedSeek => isSeekInFlight || _hasUnrenderedSeek;

  /// Whether the newly installed player finished restoring [target] and its
  /// native playback clock has advanced since then, even after a loop wraps.
  bool hasAdvancedAfterRestore(Duration target) =>
      _initialized &&
      !_isRecovering &&
      _requestedPlaying &&
      isPlaying &&
      !isBuffering &&
      _progressReported &&
      _pendingSeek == null &&
      _activeSeekTarget == null &&
      _lastRestoredTarget == clampPlaybackSeek(target, _duration);

  Stream<BrightonPlaybackEvent> get events => _events.stream;
  BrightonPlaybackMetrics get metrics =>
      _metricsTracker.snapshot(_clock.elapsed);
  bool get isInitialized => _initialized;
  bool get isRecovering => _isRecovering;
  VideoPlayerController? get videoPlayerControllerOrNull => _vp;
  Duration get position => _position;

  /// Last playback position confirmed rendered on the active surface; remains
  /// anchored to the visible pre-seek frame while [hasUnrenderedSeek] is true.
  Duration get renderedPosition => _renderedPosition;
  Duration get duration => _duration;

  /// Queries the platform player's exact current playback position rather than
  /// the 500ms-polled cached [position], falling back to [position] on error.
  Future<Duration> queryExactPosition() async {
    final vp = _vp;
    if (_disposed || !_initialized || vp == null) return _position;
    try {
      final nativePos = await vp.position;
      if (nativePos != null) return nativePos;
    } catch (_) {}
    return _position;
  }

  /// True when the active stream is initialized with an unbounded/zero duration
  /// (e.g. HLS/DASH live broadcast).
  bool get isLive => _initialized && _duration == Duration.zero;
  List<DurationRange> get buffered => _buffered;
  bool get isPlaying => _vp?.value.isPlaying ?? false;

  /// Latest requested play/pause state; buffering can make [isPlaying] false.
  bool get isPlayRequested => !_disposed && _requestedPlaying;
  bool get isCompleted => _vp?.value.isCompleted ?? false;
  bool get isFullscreen => _isFullscreen;
  double get volume => _volume;
  bool get isMuted => _volume <= 0.0;
  double get playbackSpeed => _playbackSpeed;
  BoxFit get videoFit => _videoFit ?? BoxFit.contain;
  bool get hasCustomVideoFit => _videoFit != null;
  bool get hasError => _errorMessage != null;
  BrightonVideoErrorType get errorType => _errorType;
  String get errorMessage => localizedVideoErrorMessage(_errorType);

  /// Safe for presentation and application diagnostics. The underlying custom
  /// player and native backend may still expose their own raw errors.
  String get technicalErrorMessage => _safeError(
    _errorMessage ?? _vp?.value.errorDescription ?? 'Unknown video error',
  );
  Uri? get resolvedPlaybackUri => _resolvedPlaybackUri;
  bool get isUsingLocalProxy => _isProxyUri(_resolvedPlaybackUri);
  bool get isBuffering => _isRecovering || (_vp?.value.isBuffering ?? false);
  Duration get bufferedDuration => _buffered.fold(
    Duration.zero,
    (end, range) => range.end > end ? range.end : end,
  );
  BrightonVideoCacheState get cacheState => _cacheCoordinator.state;
  String? get cacheStateError => _cacheCoordinator.rawError == null
      ? null
      : _safeError(_cacheCoordinator.rawError!);
  String get cacheStateText => _cacheCoordinator.stateText;

  String _safeError(String message) =>
      redactVideoError(message, sourceUrl: sourceUrl, headers: httpHeaders);

  Map<String, String> get _headers => {
    ...?httpHeaders,
    'CUSTOM-CACHE-ID': ?customCacheId,
  };

  bool get _isLocalSource => isLocalPlaybackUri(_sourceUri);
  bool _isCurrent(int generation) => !_disposed && generation == _generation;
  bool _isProxyUri(Uri? uri) => isLoopbackProxyUri(uri, _sourceUri);

  BrightonPlaybackRoute? _routeFor(Uri? uri) => uri == null
      ? null
      : _isProxyUri(uri)
      ? BrightonPlaybackRoute.proxy
      : BrightonPlaybackRoute.direct;

  String? get _diagnosticMediaId => mediaId ?? customCacheId;

  BrightonFallbackReason _classifyFallbackReason(
    Object? error, {
    bool fromResolve = false,
    bool fromResume = false,
    bool fromRuntime = false,
  }) {
    if (fromResolve) {
      return error is TimeoutException
          ? BrightonFallbackReason.proxyResolveTimeout
          : BrightonFallbackReason.proxyResolveError;
    }
    if (error is TimeoutException) {
      return BrightonFallbackReason.proxyInitTimeout;
    }
    final text = (error?.toString() ?? '').toLowerCase();
    if (text.contains('range') ||
        text.contains('416') ||
        text.contains('412') ||
        text.contains('representation') ||
        text.contains('unsatisfiable') ||
        text.contains('truncated_body') ||
        text.contains('response_body_too_long')) {
      return BrightonFallbackReason.proxyRangeProtocol;
    }
    if (text.contains('invalid response code') ||
        text.contains('responsecode') ||
        text.contains('status code') ||
        text.contains('http') ||
        text.contains('403') ||
        text.contains('404') ||
        text.contains('502') ||
        text.contains('503') ||
        text.contains('500')) {
      return BrightonFallbackReason.proxyHttpStatus;
    }
    if (text.contains('codec') ||
        text.contains('decoder') ||
        text.contains('extractor') ||
        text.contains('parser') ||
        text.contains('unrecognized') ||
        text.contains('malformed') ||
        text.contains('format') ||
        text.contains('unsupported') ||
        text.contains('corrupt')) {
      return BrightonFallbackReason.playerParseOrDecode;
    }
    if (fromResume) return BrightonFallbackReason.proxyResumeRecovery;
    if (fromRuntime) return BrightonFallbackReason.proxyRuntimeError;
    return BrightonFallbackReason.unknown;
  }

  void _recordFallback(BrightonFallbackReason reason) {
    _metricsTracker.onFallbackStarted(reason);
    _record(BrightonPlaybackEventType.fallbackStarted, fallbackReason: reason);
    if (kDebugMode) {
      debugPrint(
        '[BrightonVideoController] fallback item=${_diagnosticMediaId ?? 'unnamed'} '
        'reason=${reason.shortLabel} elapsedMs=${_clock.elapsedMilliseconds}',
      );
    }
  }

  void _record(
    BrightonPlaybackEventType type, {
    Uri? uri,
    int? operationId,
    Duration? position,
    BrightonFallbackReason? fallbackReason,
  }) {
    if (_events.isClosed) return;
    _events.add(
      BrightonPlaybackEvent(
        type: type,
        elapsed: _clock.elapsed,
        generation: _generation,
        route: _routeFor(uri ?? _resolvedPlaybackUri),
        operationId: operationId,
        position: position,
        fallbackReason: fallbackReason,
        mediaId: _diagnosticMediaId,
      ),
    );
  }

  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
    if (!_disposed) _presentation.notifyListeners();
  }

  void _notify({bool progressOnly = false}) {
    if (_disposed) return;
    _notifyTimer?.cancel();
    _lastNotify = _clock.elapsed;
    if (progressOnly) {
      super.notifyListeners();
    } else {
      notifyListeners();
    }
  }

  void _notifyProgress() {
    final remaining = _notifyInterval - (_clock.elapsed - _lastNotify);
    if (remaining <= Duration.zero) {
      _notify(progressOnly: true);
    } else if (!(_notifyTimer?.isActive ?? false)) {
      _notifyTimer = Timer(remaining, () => _notify(progressOnly: true));
    }
  }

  void _setError(Object error, [StackTrace? stackTrace]) {
    if (_disposed) return;
    _initialized = false;
    _isRecovering = false;
    _errorMessage = error.toString();
    _errorType = classifyVideoError(_errorMessage!);
    _metricsTracker.onError(_clock.elapsed);
    _record(BrightonPlaybackEventType.failed);
    _notify();
  }

  void _clearError() {
    _errorMessage = null;
    _errorType = BrightonVideoErrorType.unknown;
  }

  /// Concurrent calls share one initialization. A ready controller is reused.
  Future<void> initialize() {
    if (_disposed) return Future.value();
    final pending = _initializationFuture;
    if (pending != null) return pending;
    if (_isRecovering) {
      return _recoveryFuture ?? _resumeFuture ?? Future.value();
    }
    if (_initialized && !hasError) return Future.value();
    late final Future<void> task;
    task = _initialize(++_generation).whenComplete(() {
      if (identical(_initializationFuture, task)) _initializationFuture = null;
    });
    _initializationFuture = task;
    return task;
  }

  Future<void> _initialize(int generation) async {
    _metricsTracker.onInitStarted(_clock.elapsed);
    _record(BrightonPlaybackEventType.initializationStarted);
    _cacheCoordinator.cancelScheduledBackgroundDownload();
    _notifyTimer?.cancel();
    _detachPlayer();
    _seekFuture = null;
    _playIntentFuture = null;
    _lastRestoredTarget = null;
    _lastRestoredOperationId = null;
    _initialized = false;
    _isRecovering = false;
    _didFallbackToOrigin = false;
    _didRetryProxyRuntimeError = false;
    _progressReported = false;
    _nativeStartPositionTarget = null;
    _nativeStartPositionApplied = false;
    _nativeStartPositionAnchor = null;
    _lastGoodValue = null;
    _position = _renderedPosition = _duration = Duration.zero;
    _buffered = const [];
    _resolvedPlaybackUri = null;
    _clearError();
    // Store the shared future before listeners can request initialization.
    await Future<void>.value();
    if (!_isCurrent(generation)) return;
    _notify();
    try {
      final origin =
          _activeQualityTrack?.uri ?? _sourceUri ?? Uri.parse(sourceUrl);
      final preferProxy =
          !_isLocalSource &&
          _activeQualityTrack == null &&
          shouldPreferProxyPlayback(
            strategy: playbackStrategy,
            cacheAdapter: cacheAdapter,
            sourceUrl: sourceUrl,
            headers: _headers,
            mediaFormat: resolvedMediaFormat,
          );
      if (!_isCurrent(generation)) return;
      final initStartedAt = _clock.elapsed;
      final startedAsPrewarm = !_isActivePlayback;
      final proxyHealth = cacheAdapter is VideoCacheProxyHealth
          ? cacheAdapter as VideoCacheProxyHealth
          : null;
      Uri uri;
      try {
        // The direct path has no cache/proxy initialization dependency.
        uri = !preferProxy
            ? origin
            : await cacheAdapter
                  .resolvePlayableUri(
                    sourceUrl,
                    headers: _headers,
                    preferProxy: preferProxy,
                  )
                  .timeout(const Duration(seconds: 2));
      } catch (error) {
        if (preferProxy && _isCurrent(generation)) {
          if (!_isActivePlayback) {
            _initializationFuture = null;
            return;
          }
          _didFallbackToOrigin = true;
          _recordFallback(_classifyFallbackReason(error, fromResolve: true));
        }
        uri = origin;
      }
      if (!_isCurrent(generation)) return;
      final selectedRoute = _routeFor(uri);
      if (selectedRoute != null) {
        _metricsTracker.onRouteSelected(selectedRoute);
      }
      _record(BrightonPlaybackEventType.routeSelected, uri: uri);
      _notify();
      VideoPlayerController player;
      var activeProxyRetryUsed = false;
      Duration? remainingInitBudget;
      while (true) {
        final proxyBudget = _isProxyUri(uri)
            ? _ProxyInitBudget(startedAsPrewarm: !_isActivePlayback)
            : null;
        final bytesBeforeAttempt =
            proxyHealth?.activeUpstreamBytes(sourceUrl) ?? 0;
        try {
          player = await _createPlayer(
            uri,
            generation,
            proxyBudget: proxyBudget,
            timeoutOverride: remainingInitBudget,
            startPosition: _pendingSeek,
          );
          break;
        } catch (error) {
          if (!_isCurrent(generation) || !_isProxyUri(uri)) rethrow;
          if (!_isActivePlayback) {
            // Non-active prewarm timed out or failed on proxy: release the
            // native player and park cleanly without falling back to direct
            // origin so first genuine activation gets an active PROXY attempt.
            _initializationFuture = null;
            return;
          }
          final shouldRetryPromotedPrewarm =
              startedAsPrewarm &&
              !(proxyBudget?.activeBudgetExhausted ?? false) &&
              !activeProxyRetryUsed;
          final elapsed = _clock.elapsed - initStartedAt;
          final remaining = initializationTimeout - elapsed;
          final shouldRetryRecoverableActiveInit =
              !shouldRetryPromotedPrewarm &&
              !activeProxyRetryUsed &&
              proxyHealth != null &&
              remaining > Duration.zero &&
              _isRecoverableProxyInitError(
                error,
                proxyHealth,
                bytesBeforeAttempt,
              );
          if (shouldRetryPromotedPrewarm || shouldRetryRecoverableActiveInit) {
            // Wait for the failed native player to release before creating the
            // single same-proxy retry so we stay within Android's 2-decoder
            // budget and share the selected item's total initialization budget.
            activeProxyRetryUsed = true;
            if (shouldRetryRecoverableActiveInit) {
              remainingInitBudget = remaining;
            }
            if (_releaseTasks.isNotEmpty) {
              await Future.wait(_releaseTasks.toList(growable: false))
                  .timeout(const Duration(milliseconds: 1200))
                  .catchError((Object _) => const <void>[]);
            }
            if (!_isCurrent(generation) || !_isActivePlayback) {
              if (_isCurrent(generation)) _initializationFuture = null;
              return;
            }
            continue;
          }
          _didFallbackToOrigin = true;
          _recordFallback(_classifyFallbackReason(error));
          uri = origin;
          player = await _createPlayer(
            uri,
            generation,
            startPosition: _pendingSeek,
          );
          break;
        }
      }
      // Apply any pre-queued restore seek before exposing the player surface
      // so restored sessions never flash frame 0 or clear recovery early.
      var watchingFrame = false;
      Duration? nativeStartPos;
      if (_pendingSeek != null &&
          _pendingSeek! > Duration.zero &&
          _nativeStartPositionTarget != null &&
          isNativeStartPositionSupported) {
        try {
          nativeStartPos = await player.position;
        } catch (_) {}
        if (!_isCurrent(generation)) {
          unawaited(_releasePlayer(player));
          return;
        }
      }
      Duration? installedPositionOverride;
      while (_pendingSeek != null && _isCurrent(generation)) {
        final target = clampPlaybackSeek(_pendingSeek!, player.value.duration);
        final operationId = _pendingSeekOperationId;
        final revision = _seekRevision;
        _pendingSeek = null;
        _pendingSeekOperationId = null;
        _lastRestoredTarget = target;
        _lastRestoredOperationId = operationId;
        if (frameBinding != null) {
          if (!watchingFrame) {
            watchingFrame = true;
            _frameTracker.watch(
              player: player,
              generation: generation,
              isDisposed: () => _disposed,
              isCurrentPlayer: () =>
                  _isCurrent(generation) &&
                  (_vp == null || identical(_vp, player)),
              getSeekRevision: () => _seekRevision,
              target: target,
              operationId: operationId,
              onFrameObserved: (frame) =>
                  _onNativeFrameObserved(player, generation, frame),
            );
          }
          await _frameTracker.arm(
            player: player,
            isDisposed: _disposed,
            generation: generation,
            seekRevision: revision,
            target: target,
            operationId: operationId,
          );
          if (!_isCurrent(generation)) {
            unawaited(_releasePlayer(player));
            return;
          }
        }
        final alreadyPreparedAtTarget =
            nativeStartPos != null &&
            (nativeStartPos - target).abs() <=
                const Duration(milliseconds: 500);
        if (alreadyPreparedAtTarget) {
          _nativeStartPositionApplied = true;
          installedPositionOverride = nativeStartPos;
          nativeStartPos = null;
        } else {
          nativeStartPos = null;
          await player.seekTo(target);
          if (!_isCurrent(generation)) {
            unawaited(_releasePlayer(player));
            return;
          }
        }
        if (_pendingSeek == null && revision == _seekRevision) {
          _record(
            operationId == null
                ? BrightonPlaybackEventType.positionRestored
                : BrightonPlaybackEventType.seekCompleted,
            operationId: operationId,
            position: target,
          );
        }
      }
      if (!_installPlayer(
        player,
        uri,
        generation,
        alreadyWatchingFrame: watchingFrame,
        initialPositionOverride: installedPositionOverride,
      )) {
        return;
      }
      if (_pendingSeek != null) await _flushPendingSeeks();
      await _syncPlayIntent();
      if (!_isCurrent(generation) || hasError) return;
      // Proxy playback already writes its fetched segments into the cache.
      if (enableBackgroundCaching && !_isLocalSource && !isUsingLocalProxy) {
        _cacheCoordinator.scheduleBackgroundDownload(
          () => _isCurrent(generation),
        );
      }
      unawaited(refreshCacheState());
    } catch (error, stack) {
      if (_isCurrent(generation)) _setError(error, stack);
    }
  }

  bool _isRecoverableProxyInitError(
    Object error,
    VideoCacheProxyHealth health,
    int bytesBeforeAttempt,
  ) {
    if (error is TimeoutException) return false;
    // Only retry on the same local Range proxy when this attempt actually
    // delivered data (proving the local proxy/cache path is alive) and Media3
    // hit a transient extractor/range desync (416, Source error, NoDeclaredBrand).
    if (health.activeUpstreamBytes(sourceUrl) <= bytesBeforeAttempt) {
      return false;
    }
    final reason = _classifyFallbackReason(error);
    if (reason == BrightonFallbackReason.proxyHttpStatus) return false;
    final text = error.toString().toLowerCase();
    return reason == BrightonFallbackReason.proxyRangeProtocol ||
        reason == BrightonFallbackReason.unknown ||
        text.contains('nodeclaredbrand') ||
        text.contains('source error');
  }

  Future<VideoPlayerController> _createPlayer(
    Uri uri,
    int generation, {
    _ProxyInitBudget? proxyBudget,
    Duration? timeoutOverride,
    Duration? startPosition,
  }) async {
    if (!_isCurrent(generation)) {
      throw StateError('Playback operation cancelled');
    }
    final effectiveInitTimeout = timeoutOverride ?? initializationTimeout;
    final type = viewType ?? VideoViewType.textureView;
    final adapter = cacheAdapter;
    if (adapter is VideoCachePlaybackPolicy) {
      (adapter as VideoCachePlaybackPolicy).validatePlaybackUri(uri);
    }
    final baseHeaders = _isLocalSource
        ? const <String, String>{}
        : adapter is VideoCachePlaybackHeaders
        ? (adapter as VideoCachePlaybackHeaders).playbackHeaders(uri, _headers)
        : _headers;
    final useNativeStartHeader =
        startPosition != null &&
        startPosition > Duration.zero &&
        isNativeStartPositionSupported;
    _nativeStartPositionTarget = useNativeStartHeader ? startPosition : null;
    _nativeStartPositionApplied = false;
    final playbackHeaders = useNativeStartHeader
        ? <String, String>{
            ...baseHeaders,
            brightonStartPositionHeader: startPosition.inMilliseconds
                .toString(),
          }
        : baseHeaders;
    final player =
        playerFactory?.call(uri, playbackHeaders, type) ??
        createDefaultNativeVideoPlayer(
          uri,
          playbackHeaders,
          type,
          formatHint: resolvedMediaFormat.videoFormatHint,
        );
    _ownedPlayers.add(player);
    try {
      final initFuture = player.initialize();
      if (!_isProxyUri(uri)) {
        await initFuture.timeout(effectiveInitTimeout);
      } else {
        final health = adapter is VideoCacheProxyHealth
            ? adapter as VideoCacheProxyHealth
            : null;
        var lastBytes = health?.activeUpstreamBytes(sourceUrl) ?? 0;
        final firstTimeout = proxyTimeout < effectiveInitTimeout
            ? proxyTimeout
            : effectiveInitTimeout;
        try {
          await initFuture.timeout(firstTimeout);
        } on TimeoutException {
          var remaining = effectiveInitTimeout - firstTimeout;
          if (proxyBudget != null &&
              proxyBudget.startedAsPrewarm &&
              !proxyBudget.activeBudgetGranted &&
              _isActivePlayback) {
            proxyBudget.activeBudgetGranted = true;
            remaining = effectiveInitTimeout;
            lastBytes = health?.activeUpstreamBytes(sourceUrl) ?? 0;
          }
          if (health == null ||
              remaining <= Duration.zero ||
              !health.hasActiveUpstreamRequest(sourceUrl)) {
            rethrow;
          }
          // Allow bounded progress slices up to initializationTimeout, but
          // fail fast (at most one extra slice) if an active upstream stops
          // advancing. Non-active prewarmed neighbors intentionally yield
          // loader slots to the active item and wait up to initializationTimeout
          // without prematurely falling back to direct origin.
          while (remaining > Duration.zero) {
            final slice = remaining < proxyTimeout ? remaining : proxyTimeout;
            remaining -= slice;
            try {
              await initFuture.timeout(slice);
              break;
            } on TimeoutException {
              final currentBytes = health.activeUpstreamBytes(sourceUrl);
              final progressing = currentBytes > lastBytes;
              lastBytes = currentBytes;
              if (proxyBudget != null &&
                  proxyBudget.startedAsPrewarm &&
                  !proxyBudget.activeBudgetGranted &&
                  _isActivePlayback) {
                if (!health.hasActiveUpstreamRequest(sourceUrl)) {
                  rethrow;
                }
                // Promoted from non-active prewarm to active during this slice:
                // grant one fresh bounded active initializationTimeout on PROXY.
                proxyBudget.activeBudgetGranted = true;
                remaining = initializationTimeout;
                continue;
              }
              if (remaining <= Duration.zero ||
                  (_isActivePlayback && !progressing) ||
                  !health.hasActiveUpstreamRequest(sourceUrl)) {
                if (proxyBudget != null && proxyBudget.activeBudgetGranted) {
                  proxyBudget.activeBudgetExhausted = true;
                }
                rethrow;
              }
            }
          }
        }
      }
      if (!_isCurrent(generation)) {
        throw StateError('Playback operation cancelled');
      }
      await player.setLooping(loop);
      if (!_isCurrent(generation)) {
        throw StateError('Playback operation cancelled');
      }
      if (_volume != 1.0) {
        await player.setVolume(_volume);
        if (!_isCurrent(generation)) {
          throw StateError('Playback operation cancelled');
        }
      }
      if (_playbackSpeed != 1.0) {
        await player.setPlaybackSpeed(_playbackSpeed);
        if (!_isCurrent(generation)) {
          throw StateError('Playback operation cancelled');
        }
      }
      return player;
    } catch (_) {
      // Native disposal may wait for creation; it must not delay fallback.
      unawaited(_releasePlayer(player));
      rethrow;
    }
  }

  bool _installPlayer(
    VideoPlayerController player,
    Uri uri,
    int generation, {
    bool alreadyWatchingFrame = false,
    Duration? initialPositionOverride,
  }) {
    if (!_isCurrent(generation)) {
      unawaited(_releasePlayer(player));
      return false;
    }
    _detachPlayer(keepFrameWatch: alreadyWatchingFrame);
    _vp = player;
    _resolvedPlaybackUri = uri;
    _initialized = true;
    _isRecovering = false;
    _clearError();
    _copySnapshot(player.value);
    if (initialPositionOverride != null &&
        initialPositionOverride > Duration.zero) {
      _position = clampPlaybackSeek(initialPositionOverride, _duration);
      _lastGoodValue = player.value.copyWith(position: _position);
      _nativeStartPositionAnchor =
          _nativeStartPositionApplied &&
              player.value.position == Duration.zero &&
              _position > Duration.zero
          ? _position
          : null;
    } else {
      _nativeStartPositionAnchor = null;
    }
    if (_pendingSeek != null) {
      _position = clampPlaybackSeek(_pendingSeek!, _duration);
      _nativeStartPositionAnchor = null;
    }
    if (!hasUnrenderedSeek) {
      _renderedPosition = _position;
    }
    _volume = player.value.volume;
    if (_volume > 0.0) _lastNonZeroVolume = _volume;
    _playbackSpeed = player.value.playbackSpeed;
    _progressReported = false;
    _metricsTracker.onNativeReady(_clock.elapsed, _routeFor(uri));
    _metricsTracker.onBufferingChanged(
      player.value.isBuffering,
      _clock.elapsed,
    );
    _record(BrightonPlaybackEventType.nativeReady, uri: uri);
    if (!alreadyWatchingFrame) {
      _frameTracker.watch(
        player: player,
        generation: generation,
        isDisposed: () => _disposed,
        isCurrentPlayer: () => _isCurrent(generation) && identical(_vp, player),
        getSeekRevision: () => _seekRevision,
        target: _pendingSeek ?? _activeSeekTarget ?? _lastRestoredTarget,
        operationId:
            _pendingSeekOperationId ??
            _activeSeekOperationId ??
            _lastRestoredOperationId,
        onFrameObserved: (frame) =>
            _onNativeFrameObserved(player, generation, frame),
      );
    }
    _vpListener = () => _onPlayerChanged(player, generation);
    player.addListener(_vpListener!);
    _notify();
    return true;
  }

  void _copySnapshot(VideoPlayerValue value) {
    _position = value.position;
    _duration = value.duration;
    _buffered = List.unmodifiable(value.buffered);
    _lastGoodValue = value;
    if (!hasUnrenderedSeek) {
      _renderedPosition = value.position;
    }
  }

  void _onNativeFrameObserved(
    VideoPlayerController player,
    int generation,
    BrightonOutputFrame frame,
  ) {
    if (!_isCurrent(generation) || !identical(_vp, player)) return;
    final isTimedFrame =
        frame.evidence == BrightonFrameEvidence.aboutToRender ||
        frame.evidence == BrightonFrameEvidence.textureBufferProvided;
    if (!isTimedFrame || frame.pts == null) {
      return;
    }
    if (!_hasUnrenderedSeek ||
        _pendingSeek != null ||
        _activeSeekTarget != null) {
      return;
    }
    final target = _lastRestoredTarget;
    final pts = frame.pts!;
    const tolerance = Duration(milliseconds: 500);
    final matchesTarget =
        target == null ||
        target <= Duration.zero ||
        (pts - target).abs() <= tolerance ||
        (_requestedPlaying && pts >= target - tolerance);
    if (!matchesTarget) return;
    _hasUnrenderedSeek = false;
    _renderedPosition = clampPlaybackSeek(pts, _duration);
    _notify();
  }

  void _onPlayerChanged(VideoPlayerController player, int generation) {
    if (!_isCurrent(generation) || !identical(_vp, player)) return;
    final value = player.value;
    // Error values deliberately have isInitialized=false in video_player.
    if (value.hasError) {
      if (_isRecovering) return;
      if (isUsingLocalProxy && !_didFallbackToOrigin) {
        if (!_isActivePlayback) {
          // Non-active prewarmed player errored while paused: detach and park
          // instead of proactively falling back to direct origin.
          _detachPlayer();
          _initialized = false;
          _resolvedPlaybackUri = null;
          _notify();
          return;
        }
        final reason = _classifyFallbackReason(
          value.errorDescription,
          fromRuntime: true,
        );
        final proxyUri = _resolvedPlaybackUri;
        if (proxyUri != null &&
            !_didRetryProxyRuntimeError &&
            cacheAdapter is VideoCacheProxyHealth) {
          // Perform at most one bounded same-proxy native reopen to reset a
          // desynced Media3 extractor from byte 0 before falling back to origin.
          unawaited(
            _startProxyRuntimeReopen(
              _lastGoodValue,
              proxyUri: proxyUri,
              fallbackReason: reason,
            ),
          );
          return;
        }
        unawaited(_startOriginRecovery(_lastGoodValue, reason: reason));
      } else {
        _setError(value.errorDescription ?? 'Video playback failed');
      }
      return;
    }
    if (!value.isInitialized || _isRecovering) return;
    final previous = _lastGoodValue;
    final anchor = _nativeStartPositionAnchor;
    var effectiveValue = value;
    if (anchor != null) {
      if (value.position > Duration.zero || value.isCompleted) {
        _nativeStartPositionAnchor = null;
      } else {
        final onlyPositionCouldHaveChanged =
            previous != null &&
            previous.isPlaying == value.isPlaying &&
            previous.isBuffering == value.isBuffering &&
            previous.isCompleted == value.isCompleted &&
            previous.volume == value.volume &&
            previous.playbackSpeed == value.playbackSpeed &&
            previous.size == value.size &&
            listEquals(previous.buffered, value.buffered);
        final likelyLoopWrapToZero =
            onlyPositionCouldHaveChanged &&
            loop &&
            value.isPlaying &&
            value.duration > Duration.zero &&
            anchor + const Duration(seconds: 2) >= value.duration;
        if (likelyLoopWrapToZero) {
          _nativeStartPositionAnchor = null;
        } else {
          effectiveValue = value.copyWith(position: anchor);
        }
      }
    }
    final loopedAdvance =
        loop &&
        effectiveValue.duration > Duration.zero &&
        previous != null &&
        previous.position > Duration.zero &&
        effectiveValue.position < previous.position &&
        previous.position + const Duration(seconds: 2) >=
            effectiveValue.duration;
    if (_hasUnrenderedSeek &&
        _activeSeekTarget == null &&
        _pendingSeek == null &&
        !effectiveValue.isBuffering &&
        ((effectiveValue.isPlaying &&
                previous != null &&
                (effectiveValue.position > previous.position ||
                    loopedAdvance)) ||
            !_requestedPlaying)) {
      _hasUnrenderedSeek = false;
    }
    if (!_progressReported &&
        _activeSeekTarget == null &&
        _pendingSeek == null &&
        previous != null &&
        effectiveValue.isPlaying &&
        (effectiveValue.position > previous.position || loopedAdvance)) {
      _progressReported = true;
      _metricsTracker.onFirstProgress(_clock.elapsed);
      _record(
        BrightonPlaybackEventType.playbackProgressObserved,
        position: effectiveValue.position,
      );
    }
    _metricsTracker.onBufferingChanged(
      effectiveValue.isBuffering,
      _clock.elapsed,
    );
    _copySnapshot(effectiveValue);
    final stateChanged =
        previous == null ||
        previous.isPlaying != value.isPlaying ||
        previous.isBuffering != value.isBuffering ||
        previous.isCompleted != value.isCompleted ||
        previous.volume != value.volume ||
        previous.playbackSpeed != value.playbackSpeed ||
        previous.size != value.size;
    if (stateChanged) {
      _notify();
    } else {
      _notifyProgress();
    }
  }

  /// Queries native audio tracks (e.g. HLS `#EXT-X-MEDIA:TYPE=AUDIO` renditions)
  /// exposed by the active platform player.
  Future<List<BrightonAudioTrack>> getAudioTracks() async {
    final player = _vp;
    if (_disposed ||
        !_initialized ||
        player == null ||
        !player.isAudioTrackSupportAvailable()) {
      return const [];
    }
    try {
      final raw = await player.getAudioTracks();
      if (_disposed || !identical(player, _vp)) return const [];
      final mapped = [
        for (final track in raw)
          BrightonAudioTrack(
            id: track.id,
            label: track.label,
            language: track.language,
            isSelected: track.isSelected,
            bitrate: track.bitrate,
            sampleRate: track.sampleRate,
            channelCount: track.channelCount,
            codec: track.codec,
          ),
      ];
      _activeAudioTrack = mapped.where((t) => t.isSelected).firstOrNull;
      return List.unmodifiable(mapped);
    } catch (_) {
      return const [];
    }
  }

  /// Switches the active native audio track without reopening playback.
  Future<bool> selectAudioTrack(String trackId) async {
    final player = _vp;
    if (_disposed ||
        !_initialized ||
        player == null ||
        !player.isAudioTrackSupportAvailable()) {
      return false;
    }
    try {
      await player.selectAudioTrack(trackId);
      if (_disposed || !identical(player, _vp)) return false;
      final refreshed = await getAudioTracks();
      _activeAudioTrack ??= refreshed.where((t) => t.id == trackId).firstOrNull;
      _notify();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Queries native video tracks (HLS variants / ABR qualities) from the
  /// underlying player, sorted highest resolution/bitrate first.
  Future<List<BrightonQualityTrack>> getNativeQualityTracks({
    bool includeAutoTrack = true,
    String autoLabel = 'Auto',
  }) async {
    final player = _vp;
    if (_disposed ||
        !_initialized ||
        player == null ||
        !player.isVideoTrackSupportAvailable()) {
      return const [];
    }
    try {
      final raw = await player.getVideoTracks();
      if (_disposed || !identical(player, _vp)) return const [];
      _nativeVideoTracks = List.unmodifiable(raw);
      final base = _sourceUri ?? Uri.parse(sourceUrl);
      final tracks =
          [
            for (final track in raw)
              BrightonQualityTrack(
                id: track.id,
                nativeTrackId: track.id,
                label:
                    track.label ??
                    (track.height != null ? '${track.height}p' : track.id),
                uri: base,
                bandwidth: track.bitrate,
                width: track.width,
                height: track.height,
                codecs: track.codec,
                frameRate: track.frameRate,
              ),
          ]..sort((a, b) {
            final hCmp = (b.height ?? 0).compareTo(a.height ?? 0);
            if (hCmp != 0) return hCmp;
            return (b.bandwidth ?? 0).compareTo(a.bandwidth ?? 0);
          });
      if (!includeAutoTrack) return List.unmodifiable(tracks);
      return List.unmodifiable([
        BrightonQualityTrack(
          id: 'auto',
          nativeTrackId: 'auto',
          label: autoLabel,
          uri: base,
          isAuto: true,
        ),
        ...tracks,
      ]);
    } catch (_) {
      return const [];
    }
  }

  /// Switches playback to a new quality/rendition [track] (e.g. an HLS variant
  /// parsed by [BrightonHlsManifestParser] or queried via [getNativeQualityTracks])
  /// while preserving current playback position, volume, speed, and audio tracks.
  ///
  /// Uses in-place native adaptive track selection when available on the active
  /// HLS/DASH player, falling back to reopening [track.uri] otherwise.
  Future<void> switchQuality(BrightonQualityTrack track) async {
    if (_disposed) return;
    final player = _vp;
    if (player != null &&
        _initialized &&
        !_isRecovering &&
        player.isVideoTrackSupportAvailable()) {
      final shouldTryNative =
          track.nativeTrackId != null ||
          resolvedMediaFormat.isAdaptiveStream ||
          _nativeVideoTracks.isNotEmpty;
      if (shouldTryNative) {
        try {
          if (track.isAuto) {
            await player.selectVideoTrack(null);
            if (_disposed || !identical(player, _vp)) return;
            _activeQualityTrack = track;
            _notify();
            return;
          }
          var nativeTracks = _nativeVideoTracks;
          if (nativeTracks.isEmpty) {
            nativeTracks = List.unmodifiable(await player.getVideoTracks());
            if (_disposed || !identical(player, _vp)) return;
            _nativeVideoTracks = nativeTracks;
          }
          final matched = _matchNativeVideoTrack(track, nativeTracks);
          if (matched != null) {
            await player.selectVideoTrack(matched);
            if (_disposed || !identical(player, _vp)) return;
            _activeQualityTrack = track;
            _notify();
            return;
          }
        } catch (_) {
          // Fall back to reopening when native track switching is unsupported.
        }
      }
    }

    if (_disposed) return;
    _activeQualityTrack = track;
    final saved = _lastGoodValue;
    final generation = _beginReplacement(saved);
    late final Future<void> task;
    task = _reopenPlayer(track.uri, generation, saved).whenComplete(() {
      if (identical(_recoveryFuture, task)) _recoveryFuture = null;
    });
    _recoveryFuture = task;
    return task;
  }

  VideoTrack? _matchNativeVideoTrack(
    BrightonQualityTrack track,
    List<VideoTrack> nativeTracks,
  ) {
    if (track.nativeTrackId != null) {
      for (final candidate in nativeTracks) {
        if (candidate.id == track.nativeTrackId) return candidate;
      }
    }
    if (!resolvedMediaFormat.isAdaptiveStream && _nativeVideoTracks.isEmpty) {
      return null;
    }
    if (track.width != null && track.height != null) {
      for (final candidate in nativeTracks) {
        if (candidate.width == track.width &&
            candidate.height == track.height &&
            (track.bandwidth == null ||
                candidate.bitrate == null ||
                candidate.bitrate == track.bandwidth)) {
          return candidate;
        }
      }
    }
    if (track.height != null) {
      for (final candidate in nativeTracks) {
        if (candidate.height == track.height) return candidate;
      }
    }
    if (track.bandwidth != null) {
      VideoTrack? closest;
      var bestDelta = 1 << 62;
      for (final candidate in nativeTracks) {
        final bitrate = candidate.bitrate;
        if (bitrate == null) continue;
        final delta = (bitrate - track.bandwidth!).abs();
        if (delta < bestDelta) {
          bestDelta = delta;
          closest = candidate;
        }
      }
      return closest;
    }
    return null;
  }

  Future<void> _startProxyRuntimeReopen(
    VideoPlayerValue? saved, {
    required Uri proxyUri,
    required BrightonFallbackReason fallbackReason,
  }) {
    final pending = _recoveryFuture;
    if (pending != null) return pending;
    if (_disposed) return Future.value();
    _didRetryProxyRuntimeError = true;
    final generation = _beginReplacement(saved);
    late final Future<void> task;
    task =
        _reopenPlayer(
          proxyUri,
          generation,
          saved,
          waitForRelease: true,
          fallbackReasonOnFailure: fallbackReason,
        ).whenComplete(() {
          if (identical(_recoveryFuture, task)) _recoveryFuture = null;
        });
    _recoveryFuture = task;
    return task;
  }

  Future<void> _startOriginRecovery(
    VideoPlayerValue? saved, {
    BrightonFallbackReason reason = BrightonFallbackReason.proxyRuntimeError,
  }) {
    final pending = _recoveryFuture;
    if (pending != null) return pending;
    if (_disposed) return Future.value();
    _didFallbackToOrigin = true;
    _recordFallback(reason);
    final generation = _beginReplacement(saved);
    late final Future<void> task;
    task =
        _reopenPlayer(
          _activeQualityTrack?.uri ?? _sourceUri ?? Uri.parse(sourceUrl),
          generation,
          saved,
        ).whenComplete(() {
          if (identical(_recoveryFuture, task)) _recoveryFuture = null;
        });
    _recoveryFuture = task;
    return task;
  }

  int _beginReplacement(VideoPlayerValue? saved) {
    if (_pendingSeek == null) {
      _pendingSeek =
          _activeSeekTarget ??
          saved?.position ??
          (_position > Duration.zero ? _position : null);
      _pendingSeekOperationId = _activeSeekOperationId;
    }
    _activeSeekTarget = null;
    _activeSeekOperationId = null;
    _seekFuture = null;
    _playIntentFuture = null;
    _isRecovering = true;
    _initialized = false;
    _volumeChangedDuringReplacement = false;
    _speedChangedDuringReplacement = false;
    _metricsTracker.onBufferingChanged(true, _clock.elapsed);
    _detachPlayer();
    return ++_generation;
  }

  Future<void> _reopenPlayer(
    Uri uri,
    int generation,
    VideoPlayerValue? saved, {
    bool waitForRelease = false,
    BrightonFallbackReason? fallbackReasonOnFailure,
  }) async {
    VideoPlayerController? next;
    try {
      // Publish the recovery future before invoking factories or listeners.
      await Future<void>.value();
      if (!_isCurrent(generation)) return;
      _notify();
      if (waitForRelease && _releaseTasks.isNotEmpty) {
        // Wait for the replaced native decoder to release before creating a
        // fresh same-proxy player so we stay within Android's 2-decoder budget.
        await Future.wait(_releaseTasks.toList(growable: false))
            .timeout(const Duration(milliseconds: 1200))
            .catchError((Object _) => const <void>[]);
        if (!_isCurrent(generation)) return;
      }
      next = await _createPlayer(uri, generation, startPosition: _pendingSeek);
      if (!_isCurrent(generation)) return;
      if (saved != null) {
        final targetVolume = _volumeChangedDuringReplacement
            ? _volume
            : saved.volume;
        final targetSpeed = _speedChangedDuringReplacement
            ? _playbackSpeed
            : saved.playbackSpeed;
        await next.setVolume(targetVolume);
        if (!_isCurrent(generation)) return;
        await next.setPlaybackSpeed(targetSpeed);
        if (!_isCurrent(generation)) return;
      }
      // New seeks during recovery replace the old saved playback position.
      var watchingFrame = false;
      Duration? nativeStartPos;
      if (_pendingSeek != null &&
          _pendingSeek! > Duration.zero &&
          _nativeStartPositionTarget != null &&
          isNativeStartPositionSupported) {
        try {
          nativeStartPos = await next.position;
        } catch (_) {}
        if (!_isCurrent(generation)) return;
      }
      Duration? installedPositionOverride;
      while (_pendingSeek != null && _isCurrent(generation)) {
        final target = clampPlaybackSeek(_pendingSeek!, next.value.duration);
        final operationId = _pendingSeekOperationId;
        final revision = _seekRevision;
        _pendingSeek = null;
        _pendingSeekOperationId = null;
        _lastRestoredTarget = target;
        _lastRestoredOperationId = operationId;
        if (frameBinding != null) {
          if (!watchingFrame) {
            watchingFrame = true;
            _frameTracker.watch(
              player: next,
              generation: generation,
              isDisposed: () => _disposed,
              isCurrentPlayer: () =>
                  _isCurrent(generation) &&
                  (_vp == null || identical(_vp, next)),
              getSeekRevision: () => _seekRevision,
              target: target,
              operationId: operationId,
              onFrameObserved: (frame) =>
                  _onNativeFrameObserved(next!, generation, frame),
            );
          }
          await _frameTracker.arm(
            player: next,
            isDisposed: _disposed,
            generation: generation,
            seekRevision: revision,
            target: target,
            operationId: operationId,
          );
          if (!_isCurrent(generation)) return;
        }
        final alreadyPreparedAtTarget =
            nativeStartPos != null &&
            (nativeStartPos - target).abs() <=
                const Duration(milliseconds: 500);
        if (alreadyPreparedAtTarget) {
          _nativeStartPositionApplied = true;
          installedPositionOverride = nativeStartPos;
          nativeStartPos = null;
        } else {
          nativeStartPos = null;
          await next.seekTo(target);
          if (!_isCurrent(generation)) return;
        }
        if (_pendingSeek == null && revision == _seekRevision) {
          _record(
            operationId == null
                ? BrightonPlaybackEventType.positionRestored
                : BrightonPlaybackEventType.seekCompleted,
            operationId: operationId,
            position: target,
          );
        }
      }
      if (!_installPlayer(
        next,
        uri,
        generation,
        alreadyWatchingFrame: watchingFrame,
        initialPositionOverride: installedPositionOverride,
      )) {
        return;
      }
      await _syncPlayIntent();
      if (_isCurrent(generation)) unawaited(refreshCacheState());
    } catch (error, stack) {
      if (!_isCurrent(generation)) return;
      if (_isProxyUri(uri) && !_didFallbackToOrigin) {
        _recoveryFuture = null;
        await _startOriginRecovery(
          saved,
          reason: fallbackReasonOnFailure ?? _classifyFallbackReason(error),
        );
      } else {
        _setError(error, stack);
      }
    } finally {
      if (next != null && !identical(next, _vp)) {
        unawaited(_releasePlayer(next));
      }
    }
  }

  /// Reopens a proxy-backed player after the OS stops its local proxy server.
  Future<void> recoverAfterResume() {
    if (_disposed) return Future.value();
    final pending = _resumeFuture ?? _recoveryFuture;
    if (pending != null) return pending;
    if (!isUsingLocalProxy || _isRecovering || _initializationFuture != null) {
      return Future.value();
    }
    late final Future<void> task;
    task = _recoverAfterResume(_generation).whenComplete(() {
      if (identical(_resumeFuture, task)) _resumeFuture = null;
    });
    _resumeFuture = task;
    return task;
  }

  Future<void> _recoverAfterResume(int generation) async {
    final adapter = cacheAdapter;
    if (adapter is! VideoCacheLifecycleAdapter) return;
    await Future<void>.value();
    if (!_isCurrent(generation)) return;
    try {
      final restarted = await (adapter as VideoCacheLifecycleAdapter)
          .recoverIfNeeded()
          .timeout(const Duration(seconds: 3));
      if (!restarted || !_isCurrent(generation)) return;
      final saved = _lastGoodValue;
      final uri = _resolvedPlaybackUri!;
      final replacement = _beginReplacement(saved);
      await _reopenPlayer(uri, replacement, saved);
    } catch (error) {
      if (_isCurrent(generation)) {
        await _startOriginRecovery(
          _lastGoodValue,
          reason: _classifyFallbackReason(error, fromResume: true),
        );
      }
    }
  }

  void _detachPlayer({bool keepFrameWatch = false}) {
    if (!keepFrameWatch) _frameTracker.detach(_vp);
    final old = _vp;
    if (old != null) {
      if (_vpListener != null) old.removeListener(_vpListener!);
      unawaited(_releasePlayer(old));
    }
    _vp = null;
    _vpListener = null;
    _nativeStartPositionAnchor = null;
    _nativeVideoTracks = const [];
    _activeAudioTrack = null;
  }

  Future<void> _releasePlayer(VideoPlayerController player) {
    if (!_ownedPlayers.remove(player)) return Future.value();
    late final Future<void> task;
    task = _disposeNative(
      player,
    ).whenComplete(() => _releaseTasks.remove(task));
    _releaseTasks.add(task);
    return task;
  }

  Future<void> _disposeNative(VideoPlayerController player) async {
    // Native errors arrive from ValueNotifier callbacks. Disposal must wait until
    // their listener stack has unwound, including for injected player backends.
    await Future<void>.value();
    try {
      await player.dispose();
    } catch (error) {
      _releaseError = error;
      if (kDebugMode) debugPrint('Video player disposal failed: $error');
    }
  }

  /// Awaitable resource release for session handoff. Legacy dispose stays
  /// synchronous; Feed callers wait here before allowing another audio owner.
  Future<void> close() => _closing ??= () async {
    dispose();
    await _adapterRelease;
    await Future.wait(_releaseTasks.toList());
    if (_releaseError != null) throw StateError('Native player release failed');
  }();

  Future<void> play() async {
    if (_disposed) return;
    if (!_requestedPlaying) {
      _requestedPlaying = true;
      _notify();
    }
    final player = _vp;
    if (_initialized && player != null && player.value.isCompleted) {
      await seekTo(Duration.zero);
    }
    await _syncPlayIntent();
  }

  Future<void> pause() async {
    if (_disposed) return;
    if (_requestedPlaying) {
      _requestedPlaying = false;
      _notify();
    }
    await _syncPlayIntent();
  }

  // Serialize native play/pause commands; a later user intent always wins.
  Future<void> _syncPlayIntent() {
    final pending = _playIntentFuture;
    if (pending != null) return pending;
    final player = _vp;
    if (_disposed || !_initialized || _isRecovering || player == null) {
      return Future.value();
    }
    late final Future<void> task;
    task = _drainPlayIntent(player, _generation).whenComplete(() {
      if (identical(_playIntentFuture, task)) _playIntentFuture = null;
    });
    _playIntentFuture = task;
    return task;
  }

  Future<void> _drainPlayIntent(
    VideoPlayerController player,
    int generation,
  ) async {
    await Future<void>.value();
    bool? applied;
    try {
      while (_isCurrent(generation) &&
          identical(player, _vp) &&
          _initialized &&
          !_isRecovering &&
          applied != _requestedPlaying) {
        final playing = _requestedPlaying;
        applied = playing;
        if (playing) {
          await player.play();
        } else {
          await player.pause();
        }
      }
    } catch (error, stack) {
      if (_isCurrent(generation) && identical(player, _vp)) {
        _setError(error, stack);
      }
    }
  }

  /// Serializes native seeks and coalesces queued requests to the newest target.
  /// A request made while preparing/recovering is applied to the new player.
  Future<void> seekTo(Duration target) {
    if (_disposed) return Future.value();
    _lastRestoredTarget = null;
    _lastRestoredOperationId = null;
    _nativeStartPositionAnchor = null;
    _hasUnrenderedSeek = true;
    _pendingSeek = clampPlaybackSeek(target, _duration);
    final revision = ++_seekRevision;
    _frameTracker.invalidate(_vp);
    _pendingSeekOperationId = revision;
    _metricsTracker.onSeekRequested();
    _record(
      BrightonPlaybackEventType.seekRequested,
      operationId: revision,
      position: _pendingSeek,
    );
    _notify();
    return _flushPendingSeeks();
  }

  Future<void> _flushPendingSeeks() {
    final pending = _seekFuture;
    if (pending != null) return pending;
    final player = _vp;
    if (!_initialized || _isRecovering || player == null) {
      return _recoveryFuture ??
          _resumeFuture ??
          _initializationFuture ??
          Future.value();
    }
    late final Future<void> task;
    task = _drainSeeks(player, _generation).whenComplete(() {
      if (identical(_seekFuture, task)) _seekFuture = null;
    });
    _seekFuture = task;
    return task;
  }

  Future<void> _drainSeeks(VideoPlayerController player, int generation) async {
    await Future<void>.value();
    try {
      do {
        while (_isCurrent(generation) &&
            identical(player, _vp) &&
            _pendingSeek != null) {
          final target = clampPlaybackSeek(
            _pendingSeek!,
            player.value.duration,
          );
          final operationId = _pendingSeekOperationId;
          final revision = _seekRevision;
          _pendingSeek = null;
          _pendingSeekOperationId = null;
          _activeSeekTarget = target;
          _activeSeekOperationId = operationId;
          if (player is CompletionAwareVideoPlayerController &&
              player.value.isCompleted) {
            await player.settleCompletion();
            if (!_isCurrent(generation) || !identical(player, _vp)) return;
            if (revision != _seekRevision) continue;
          }
          if (frameBinding != null) {
            await _frameTracker.arm(
              player: _vp,
              isDisposed: _disposed,
              generation: _generation,
              seekRevision: _seekRevision,
              target: target,
              operationId: operationId,
            );
          }
          if (!_isCurrent(generation) || !identical(player, _vp)) return;
          if (revision != _seekRevision) continue;
          await player.seekTo(target);
          if (!_isCurrent(generation) || !identical(player, _vp)) return;
          _activeSeekTarget = null;
          _activeSeekOperationId = null;
          if (revision == _seekRevision) {
            _lastRestoredTarget = target;
            _lastRestoredOperationId = operationId;
          }
          // A native seek may reapply the play state captured before its await.
          await _syncPlayIntent();
          if (!_isCurrent(generation) || !identical(player, _vp)) return;
          if (_pendingSeek == null && revision == _seekRevision) {
            if (frameBinding == null &&
                !_requestedPlaying &&
                !player.value.isBuffering &&
                player.value.position == target) {
              // A paused backend without frame events may publish its only
              // position update before the native seek future completes.
              _hasUnrenderedSeek = false;
              _renderedPosition = target;
            }
            _record(
              BrightonPlaybackEventType.seekCompleted,
              operationId: operationId,
              position: target,
            );
          }
        }
        if (_isCurrent(generation) && identical(player, _vp)) _notify();
        // A listener may enqueue another seek during the completion notification.
      } while (_isCurrent(generation) &&
          identical(player, _vp) &&
          _pendingSeek != null);
    } catch (error, stack) {
      if (_isCurrent(generation) && identical(player, _vp)) {
        _activeSeekTarget = null;
        _activeSeekOperationId = null;
        _pendingSeek = null;
        _pendingSeekOperationId = null;
        _setError(error, stack);
      }
    }
  }

  void enterFullscreen() {
    if (_disposed || _isFullscreen) return;
    _isFullscreen = true;
    _notify();
  }

  void exitFullscreen() {
    if (_disposed || !_isFullscreen) return;
    _isFullscreen = false;
    _notify();
  }

  void toggleFullscreen() =>
      _isFullscreen ? exitFullscreen() : enterFullscreen();

  /// Sets the playback volume in the range `[0.0, 1.0]`.
  Future<void> setVolume(double volume) async {
    if (_disposed) return;
    final clamped = volume.clamp(0.0, 1.0).toDouble();
    if (clamped > 0.0) _lastNonZeroVolume = clamped;
    _volumeChangedDuringReplacement = true;
    if (_volume == clamped) return;
    _volume = clamped;
    _notify();
    final player = _vp;
    if (_initialized && !_isRecovering && player != null) {
      try {
        await player.setVolume(clamped);
      } catch (_) {}
    }
  }

  /// Toggles between muted (`0.0`) and the last non-zero volume.
  Future<void> toggleMute() => setVolume(
    isMuted ? (_lastNonZeroVolume > 0 ? _lastNonZeroVolume : 1.0) : 0.0,
  );

  /// Sets the playback speed multiplier (must be > 0).
  Future<void> setPlaybackSpeed(double speed) async {
    if (_disposed || speed <= 0) return;
    _speedChangedDuringReplacement = true;
    if (_playbackSpeed == speed) return;
    _playbackSpeed = speed;
    _notify();
    final player = _vp;
    if (_initialized && !_isRecovering && player != null) {
      try {
        await player.setPlaybackSpeed(speed);
      } catch (_) {}
    }
  }

  /// Sets the preferred video surface scaling mode (`contain` / `cover` / `fill`).
  void setVideoFit(BoxFit fit) {
    if (_disposed || _videoFit == fit) return;
    _videoFit = fit;
    _notify();
  }

  /// Cycles [videoFit] through [modes] (defaults to contain -> cover -> fill).
  void cycleVideoFit([
    List<BoxFit> modes = const [BoxFit.contain, BoxFit.cover, BoxFit.fill],
  ]) {
    if (_disposed || modes.isEmpty) return;
    final current = videoFit;
    final index = modes.indexOf(current);
    final next = (index < 0 || index == modes.length - 1)
        ? modes.first
        : modes[index + 1];
    setVideoFit(next);
  }

  Future<void> preCache({bool downloadNow = true}) =>
      _cacheCoordinator.preCache(downloadNow: downloadNow);

  Future<void> downloadInBackground() =>
      _cacheCoordinator.downloadInBackground();

  Future<bool> isCached({bool checkFull = false}) =>
      _cacheCoordinator.isCached(checkFull: checkFull);

  Future<void> refreshCacheState() => _cacheCoordinator.refreshCacheState();

  Future<void> removeCache({bool singleFile = false}) =>
      _cacheCoordinator.removeCache(singleFile: singleFile);

  /// Explicit cancellation also affects downloads of the same URL in other players.
  Future<void> cancelBackgroundDownload() =>
      _cacheCoordinator.cancelBackgroundDownload();

  @override
  void dispose() {
    if (_disposed) return;
    _record(BrightonPlaybackEventType.disposed);
    _disposed = true;
    scheduleMicrotask(_presentation.dispose);
    final adapter = cacheAdapter;
    if (adapter is VideoCachePriorityAdapter) {
      (adapter as VideoCachePriorityAdapter).setActivePlayback(false);
    }
    if (adapter is VideoCachePlaybackLease) {
      _adapterRelease = (adapter as VideoCachePlaybackLease)
          .releasePlayback()
          .catchError((Object error) {
            _releaseError = error;
          });
    }
    unawaited(_events.close());
    _frameTracker.dispose();
    _cacheCoordinator.dispose();
    ++_generation;
    _notifyTimer?.cancel();
    _pendingSeek = null;
    _detachPlayer();
    for (final player in _ownedPlayers.toList()) {
      unawaited(_releasePlayer(player));
    }
    super.dispose();
  }
}

class _ProxyInitBudget {
  _ProxyInitBudget({required this.startedAsPrewarm});

  final bool startedAsPrewarm;
  bool activeBudgetGranted = false;
  bool activeBudgetExhausted = false;
}

typedef JVideoController = BrightonVideoController;
