import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:video_player/video_player.dart';

import 'cache_adapter.dart';
import 'completion_aware_player.dart';
import 'error_redaction.dart';
import 'diagnostics.dart';
import 'frame_evidence.dart';

enum BrightonVideoErrorType {
  network,
  permission,
  timeout,
  notFound,
  server,
  unsupportedFormat,
  sourceUnavailable,
  unknown,
}

enum BrightonVideoCacheState {
  unknown,
  checking,
  notCached,
  partialCached,
  fullCached,
  error,
}

enum BrightonPlaybackStrategy { auto, directOnly, proxyPreferred }

/// Injectable creation of the native player, including its rendering mode.
typedef BrightonPlayerFactory =
    VideoPlayerController Function(
      Uri uri,
      Map<String, String> headers,
      VideoViewType viewType,
    );

class BrightonVideoController extends ChangeNotifier {
  BrightonVideoController({
    required this.sourceUrl,
    this.autoPlay = false,
    this.loop = false,
    Map<String, String>? httpHeaders,
    this.customCacheId,
    this.enableBackgroundCaching = false,
    this.playbackStrategy = BrightonPlaybackStrategy.auto,
    VideoCacheAdapter? cacheAdapter,
    this.playerFactory,
    this.frameBinding,
    this.viewType,
    this.initializationTimeout = const Duration(seconds: 12),
    this.proxyTimeout = const Duration(seconds: 3),
    this.backgroundCacheDelay = const Duration(seconds: 2),
  }) : httpHeaders = httpHeaders == null ? null : Map.unmodifiable(httpHeaders),
       cacheAdapter = cacheAdapter ?? FlutterVideoCacheAdapter(),
       _requestedPlaying = autoPlay;

  /// An HTTP(S) URL, a local file path/URI, a bundled Flutter asset path
  /// (`assets/...` or `asset:///...`), or an Android `content://` URI.
  final String sourceUrl;
  late final Uri? _sourceUri = _parseSourceUri(sourceUrl);
  final bool autoPlay;
  final bool loop;
  final Map<String, String>? httpHeaders;
  final String? customCacheId;
  final bool enableBackgroundCaching;
  final BrightonPlaybackStrategy playbackStrategy;
  final VideoCacheAdapter cacheAdapter;
  final BrightonPlayerFactory? playerFactory;
  final BrightonFrameBinding? frameBinding;

  /// Defaults to the official player's texture output, including on Android.
  /// Platform views remain available as an explicit, host-validated choice.
  final VideoViewType? viewType;
  final Duration initializationTimeout;
  final Duration proxyTimeout;
  final Duration backgroundCacheDelay;

  VideoPlayerController? _vp;
  VoidCallback? _vpListener;
  final Set<VideoPlayerController> _ownedPlayers = {};
  final Set<Future<void>> _releaseTasks = {};
  Future<void>? _adapterRelease;
  Object? _releaseError;
  Future<void>? _closing;
  bool _disposed = false;
  int _generation = 0;
  int _cacheGeneration = 0;
  Future<void>? _initializationFuture;
  Future<void>? _cacheRefreshFuture;
  Future<void>? _backgroundDownloadFuture;
  Future<void>? _seekFuture;
  Future<void>? _resumeFuture;
  Future<void>? _recoveryFuture;
  Future<void>? _playIntentFuture;
  Duration? _pendingSeek;
  Duration? _activeSeekTarget;
  int? _pendingSeekOperationId;
  int? _activeSeekOperationId;
  int _seekRevision = 0;
  final Stopwatch _clock = Stopwatch()..start();
  final StreamController<BrightonPlaybackEvent> _events =
      StreamController<BrightonPlaybackEvent>.broadcast();
  bool _progressReported = false;
  final ChangeNotifier _presentation = ChangeNotifier();
  Timer? _backgroundCacheTimer;
  Timer? _notifyTimer;
  Duration _lastNotify = Duration.zero;
  static const _notifyInterval = Duration(milliseconds: 150);

  bool _initialized = false;
  bool _isRecovering = false;
  bool _didFallbackToOrigin = false;
  bool _requestedPlaying;
  VideoPlayerValue? _lastGoodValue;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  List<DurationRange> _buffered = const [];
  bool _isFullscreen = false;
  String? _errorMessage;
  BrightonVideoErrorType _errorType = BrightonVideoErrorType.unknown;
  Uri? _resolvedPlaybackUri;
  BrightonVideoCacheState _cacheState = BrightonVideoCacheState.unknown;
  String? _cacheStateError;

  static int _nextFrameSession = 0, _nextFrameTicket = 0;
  final int _frameSession = ++_nextFrameSession;
  int _outputGeneration = 0;
  bool _outputActive = false;
  BrightonFrameRequest? _frameRequest;
  final _acceptedFrameEvidence = <BrightonFrameEvidence>{};
  BrightonOutputFrame? _lastOutputFrame;
  BrightonOutputFrame? get lastOutputFrame => _lastOutputFrame;
  StreamSubscription<BrightonOutputFrame>? _frameSubscription;
  final _outputFrames = StreamController<BrightonOutputFrame>.broadcast();
  Stream<BrightonOutputFrame> get outputFrames => _outputFrames.stream;

  /// Output attachment/lifecycle identity only. Does not assert OS visibility.
  void setFrameOutputActive(bool active) {
    if (_disposed || active == _outputActive) return;
    _outputActive = active;
    ++_outputGeneration;
    _invalidateFrames();
    if (active) {
      unawaited(
        _armFrames(
          target: _pendingSeek ?? _activeSeekTarget,
          operationId: _pendingSeekOperationId ?? _activeSeekOperationId,
        ),
      );
    }
  }

  void _invalidateFrames() {
    _frameRequest = null;
    _acceptedFrameEvidence.clear();
    _lastOutputFrame = null;
    final player = _vp;
    final binding = frameBinding;
    if (player != null && binding != null) {
      unawaited(
        Future<void>.sync(
          () => binding.source.disarm(player, ++_nextFrameTicket),
        ).timeout(const Duration(milliseconds: 250)).catchError((Object _) {}),
      );
    }
  }

  Future<void> _armFrames({Duration? target, int? operationId}) async {
    final player = _vp;
    final binding = frameBinding;
    if (binding == null || player == null || !_outputActive || _disposed) {
      return;
    }
    final request = BrightonFrameRequest(
      ticket: ++_nextFrameTicket,
      resourceDigest: binding.resourceDigest,
      sessionId: _frameSession,
      generation: _generation,
      operationId: operationId ?? _seekRevision,
      surfaceGeneration: _outputGeneration,
      target: target,
    );
    _frameRequest = request;
    _acceptedFrameEvidence.clear();
    _lastOutputFrame = null;
    try {
      final armed = await binding.source
          .arm(player, request)
          .timeout(const Duration(milliseconds: 250));
      if (!armed && identical(_frameRequest, request)) _frameRequest = null;
    } catch (_) {
      if (identical(_frameRequest, request)) {
        _frameRequest = null;
        unawaited(
          binding.source
              .disarm(player, request.ticket)
              .timeout(const Duration(milliseconds: 250))
              .catchError((Object _) {}),
        );
      }
    }
  }

  void _watchFrames(VideoPlayerController player, int generation) {
    final binding = frameBinding;
    if (binding == null) return;
    try {
      _frameSubscription = binding.source.watch(player).listen((frame) {
        final request = _frameRequest;
        if (!_isCurrent(generation) ||
            !identical(_vp, player) ||
            !_outputActive ||
            request == null ||
            frame.operationId != _seekRevision ||
            !request.accepts(frame)) {
          return;
        }
        if (!_acceptedFrameEvidence.add(frame.evidence)) return;
        // First-render callback has no PTS and cannot satisfy a target-frame observation.
        if (frame.pts != null) _lastOutputFrame = frame;
        _outputFrames.add(frame);
      }, onError: (Object _) {});
      unawaited(
        _armFrames(
          target: _pendingSeek ?? _activeSeekTarget,
          operationId: _pendingSeekOperationId ?? _activeSeekOperationId,
        ),
      );
    } catch (_) {
      // An optional evidence provider must not change playback availability.
    }
  }

  bool get isDisposed => _disposed;

  /// State changes that affect chrome or surface selection, excluding periodic
  /// position/buffer updates. Existing controller listeners remain compatible.
  Listenable get presentation => _presentation;
  bool get hasPlaybackProgress => _progressReported;
  Stream<BrightonPlaybackEvent> get events => _events.stream;
  bool get isInitialized => _initialized;
  bool get isRecovering => _isRecovering;
  VideoPlayerController? get videoPlayerControllerOrNull => _vp;
  Duration get position => _position;
  Duration get duration => _duration;
  List<DurationRange> get buffered => _buffered;
  bool get isPlaying => _vp?.value.isPlaying ?? false;

  /// Latest requested play/pause state; buffering can make [isPlaying] false.
  bool get isPlayRequested => !_disposed && _requestedPlaying;
  bool get isCompleted => _vp?.value.isCompleted ?? false;
  bool get isFullscreen => _isFullscreen;
  bool get hasError => _errorMessage != null;
  BrightonVideoErrorType get errorType => _errorType;
  String get errorMessage => _toUserFriendlyMessage(_errorType);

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
  BrightonVideoCacheState get cacheState => _cacheState;
  String? get cacheStateError =>
      _cacheStateError == null ? null : _safeError(_cacheStateError!);

  String _safeError(String message) =>
      redactVideoError(message, sourceUrl: sourceUrl, headers: httpHeaders);
  String get cacheStateText => switch (_cacheState) {
    BrightonVideoCacheState.unknown => 'UNKNOWN',
    BrightonVideoCacheState.checking => 'CHECKING',
    BrightonVideoCacheState.notCached => 'NOT_CACHED',
    BrightonVideoCacheState.partialCached => 'PARTIAL_CACHED',
    BrightonVideoCacheState.fullCached => 'FULL_CACHED',
    BrightonVideoCacheState.error => 'CACHE_ERROR',
  };

  Map<String, String> get _headers => {
    ...?httpHeaders,
    'CUSTOM-CACHE-ID': ?customCacheId,
  };

  static Uri? _parseSourceUri(String source) {
    final file = File(source);
    if (file.isAbsolute ||
        source.startsWith('./') ||
        source.startsWith('../')) {
      return file.absolute.uri;
    }
    if (source.startsWith('assets/')) {
      return Uri(scheme: 'asset', path: '/$source');
    }
    return Uri.tryParse(source);
  }

  static bool _isLocalUri(Uri? uri) => switch (uri?.scheme) {
    'file' || 'asset' || 'content' => true,
    _ => false,
  };

  bool get _isLocalSource => _isLocalUri(_sourceUri);

  bool _isCurrent(int generation) => !_disposed && generation == _generation;
  bool _isProxyUri(Uri? uri) =>
      uri != null &&
      !_isLocalUri(uri) &&
      (uri.host == '127.0.0.1' || uri.host == 'localhost') &&
      uri != _sourceUri;

  void _record(
    BrightonPlaybackEventType type, {
    Uri? uri,
    int? operationId,
    Duration? position,
  }) {
    if (_events.isClosed) return;
    final route = uri ?? _resolvedPlaybackUri;
    _events.add(
      BrightonPlaybackEvent(
        type: type,
        elapsed: _clock.elapsed,
        generation: _generation,
        route: route == null
            ? null
            : _isProxyUri(route)
            ? BrightonPlaybackRoute.proxy
            : BrightonPlaybackRoute.direct,
        operationId: operationId,
        position: position,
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
    _errorType = _classifyError(_errorMessage!);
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
    _record(BrightonPlaybackEventType.initializationStarted);
    _backgroundCacheTimer?.cancel();
    _notifyTimer?.cancel();
    _detachPlayer();
    _seekFuture = null;
    _playIntentFuture = null;
    _initialized = false;
    _isRecovering = false;
    _didFallbackToOrigin = false;
    _progressReported = false;
    _lastGoodValue = null;
    _position = _duration = Duration.zero;
    _buffered = const [];
    _resolvedPlaybackUri = null;
    _clearError();
    // Store the shared future before listeners can request initialization.
    await Future<void>.value();
    if (!_isCurrent(generation)) return;
    _notify();
    try {
      final origin = _sourceUri ?? Uri.parse(sourceUrl);
      final preferProxy = !_isLocalSource && _shouldPreferProxyForPlayback();
      if (!_isCurrent(generation)) return;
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
      } catch (_) {
        uri = origin;
      }
      if (!_isCurrent(generation)) return;
      _record(BrightonPlaybackEventType.routeSelected, uri: uri);
      VideoPlayerController player;
      try {
        player = await _createPlayer(uri, generation);
      } catch (_) {
        if (!_isCurrent(generation) || !_isProxyUri(uri)) rethrow;
        _didFallbackToOrigin = true;
        _record(BrightonPlaybackEventType.fallbackStarted);
        uri = origin;
        player = await _createPlayer(uri, generation);
      }
      if (!_installPlayer(player, uri, generation)) return;
      if (_pendingSeek != null) await _flushPendingSeeks();
      await _syncPlayIntent();
      if (!_isCurrent(generation) || hasError) return;
      // Proxy playback already writes its fetched segments into the cache.
      if (enableBackgroundCaching && !_isLocalSource && !isUsingLocalProxy) {
        _backgroundCacheTimer = Timer(backgroundCacheDelay, () {
          if (_isCurrent(generation)) {
            unawaited(_startBackgroundDownloadSafely());
          }
        });
      }
      unawaited(refreshCacheState());
    } catch (error, stack) {
      if (_isCurrent(generation)) _setError(error, stack);
    }
  }

  bool _shouldPreferProxyForPlayback() {
    switch (playbackStrategy) {
      case BrightonPlaybackStrategy.directOnly:
        return false;
      case BrightonPlaybackStrategy.proxyPreferred:
        return true;
      case BrightonPlaybackStrategy.auto:
        final adapter = cacheAdapter;
        try {
          return adapter is VideoCachePlaybackHint &&
              (adapter as VideoCachePlaybackHint).hasFullCacheHint(
                sourceUrl,
                headers: _headers,
              );
        } catch (_) {
          return false;
        }
    }
  }

  Future<VideoPlayerController> _createPlayer(Uri uri, int generation) async {
    if (!_isCurrent(generation)) {
      throw StateError('Playback operation cancelled');
    }
    final type = viewType ?? VideoViewType.textureView;
    final adapter = cacheAdapter;
    if (adapter is VideoCachePlaybackPolicy) {
      (adapter as VideoCachePlaybackPolicy).validatePlaybackUri(uri);
    }
    final playbackHeaders = _isLocalSource
        ? const <String, String>{}
        : adapter is VideoCachePlaybackHeaders
        ? (adapter as VideoCachePlaybackHeaders).playbackHeaders(uri, _headers)
        : _headers;
    final player =
        playerFactory?.call(uri, playbackHeaders, type) ??
        _defaultPlayer(uri, playbackHeaders, type);
    _ownedPlayers.add(player);
    try {
      await player.initialize().timeout(
        _isProxyUri(uri) ? proxyTimeout : initializationTimeout,
      );
      if (!_isCurrent(generation)) {
        throw StateError('Playback operation cancelled');
      }
      await player.setLooping(loop);
      if (!_isCurrent(generation)) {
        throw StateError('Playback operation cancelled');
      }
      return player;
    } catch (_) {
      // Native disposal may wait for creation; it must not delay fallback.
      unawaited(_releasePlayer(player));
      rethrow;
    }
  }

  VideoPlayerController _defaultPlayer(
    Uri uri,
    Map<String, String> headers,
    VideoViewType type,
  ) {
    switch (uri.scheme) {
      case 'file':
        return CompletionAwareVideoPlayerController.file(
          File.fromUri(uri),
          httpHeaders: headers,
          viewType: type,
        );
      case 'asset':
        final asset = uri.pathSegments.join('/');
        if (uri.host.isNotEmpty || asset.isEmpty) {
          throw ArgumentError(
            'Expected a Flutter asset URI such as asset:///assets/video.mp4',
          );
        }
        return CompletionAwareVideoPlayerController.asset(
          asset,
          viewType: type,
        );
      case 'content':
        if (defaultTargetPlatform != TargetPlatform.android) {
          throw UnsupportedError('Android content URIs require Android');
        }
        return CompletionAwareVideoPlayerController.contentUri(
          uri,
          viewType: type,
        );
      default:
        return CompletionAwareVideoPlayerController(
          uri,
          httpHeaders: headers,
          viewType: type,
        );
    }
  }

  bool _installPlayer(VideoPlayerController player, Uri uri, int generation) {
    if (!_isCurrent(generation)) {
      unawaited(_releasePlayer(player));
      return false;
    }
    _detachPlayer();
    _vp = player;
    _resolvedPlaybackUri = uri;
    _initialized = true;
    _isRecovering = false;
    _clearError();
    _copySnapshot(player.value);
    _progressReported = false;
    _record(BrightonPlaybackEventType.nativeReady, uri: uri);
    _watchFrames(player, generation);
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
  }

  void _onPlayerChanged(VideoPlayerController player, int generation) {
    if (!_isCurrent(generation) || !identical(_vp, player)) return;
    final value = player.value;
    // Error values deliberately have isInitialized=false in video_player.
    if (value.hasError) {
      if (_isRecovering) return;
      if (isUsingLocalProxy && !_didFallbackToOrigin) {
        unawaited(_startOriginRecovery(_lastGoodValue));
      } else {
        _setError(value.errorDescription ?? 'Video playback failed');
      }
      return;
    }
    if (!value.isInitialized || _isRecovering) return;
    final previous = _lastGoodValue;
    if (!_progressReported &&
        _activeSeekTarget == null &&
        _pendingSeek == null &&
        previous != null &&
        value.isPlaying &&
        value.position > previous.position) {
      _progressReported = true;
      _record(
        BrightonPlaybackEventType.playbackProgressObserved,
        position: value.position,
      );
    }
    _copySnapshot(value);
    final stateChanged =
        previous == null ||
        previous.isPlaying != value.isPlaying ||
        previous.isBuffering != value.isBuffering ||
        previous.isCompleted != value.isCompleted ||
        previous.size != value.size;
    if (stateChanged) {
      _notify();
    } else {
      _notifyProgress();
    }
  }

  Future<void> _startOriginRecovery(VideoPlayerValue? saved) {
    final pending = _recoveryFuture;
    if (pending != null) return pending;
    if (_disposed) return Future.value();
    _didFallbackToOrigin = true;
    _record(BrightonPlaybackEventType.fallbackStarted);
    final generation = _beginReplacement(saved);
    late final Future<void> task;
    task = _reopenPlayer(_sourceUri ?? Uri.parse(sourceUrl), generation, saved)
        .whenComplete(() {
          if (identical(_recoveryFuture, task)) _recoveryFuture = null;
        });
    _recoveryFuture = task;
    return task;
  }

  int _beginReplacement(VideoPlayerValue? saved) {
    if (_pendingSeek == null) {
      _pendingSeek = _activeSeekTarget ?? saved?.position;
      _pendingSeekOperationId = _activeSeekOperationId;
    }
    _activeSeekTarget = null;
    _activeSeekOperationId = null;
    _seekFuture = null;
    _playIntentFuture = null;
    _isRecovering = true;
    _initialized = false;
    _detachPlayer();
    return ++_generation;
  }

  Future<void> _reopenPlayer(
    Uri uri,
    int generation,
    VideoPlayerValue? saved,
  ) async {
    VideoPlayerController? next;
    try {
      // Publish the recovery future before invoking factories or listeners.
      await Future<void>.value();
      if (!_isCurrent(generation)) return;
      _notify();
      next = await _createPlayer(uri, generation);
      if (!_isCurrent(generation)) return;
      if (saved != null) {
        await next.setVolume(saved.volume);
        if (!_isCurrent(generation)) return;
        await next.setPlaybackSpeed(saved.playbackSpeed);
        if (!_isCurrent(generation)) return;
      }
      // New seeks during recovery replace the old saved playback position.
      while (_pendingSeek != null && _isCurrent(generation)) {
        final target = _clampSeek(_pendingSeek!, next.value.duration);
        final operationId = _pendingSeekOperationId;
        final revision = _seekRevision;
        _pendingSeek = null;
        _pendingSeekOperationId = null;
        await next.seekTo(target);
        if (!_isCurrent(generation)) return;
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
      if (!_installPlayer(next, uri, generation)) return;
      await _syncPlayIntent();
      if (_isCurrent(generation)) unawaited(refreshCacheState());
    } catch (error, stack) {
      if (!_isCurrent(generation)) return;
      if (_isProxyUri(uri) && !_didFallbackToOrigin) {
        await _startOriginRecovery(saved);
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
    } catch (_) {
      if (_isCurrent(generation)) await _startOriginRecovery(_lastGoodValue);
    }
  }

  void _detachPlayer() {
    _invalidateFrames();
    unawaited(_frameSubscription?.cancel().catchError((Object _) {}));
    _frameSubscription = null;
    final old = _vp;
    if (old != null) {
      if (_vpListener != null) old.removeListener(_vpListener!);
      unawaited(_releasePlayer(old));
    }
    _vp = null;
    _vpListener = null;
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
    // isPlaying describes actual playback, not native playWhenReady. Buffering
    // can report false while the native player still intends to resume.
    // Acknowledge the requested command, then drain any newer intent once.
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

  Duration _clampSeek(Duration target, Duration duration) =>
      target < Duration.zero
      ? Duration.zero
      : duration > Duration.zero && target > duration
      ? duration
      : target;

  /// Serializes native seeks and coalesces queued requests to the newest target.
  /// A request made while preparing/recovering is applied to the new player.
  Future<void> seekTo(Duration target) {
    if (_disposed) return Future.value();
    _pendingSeek = _clampSeek(target, _duration);
    final revision = ++_seekRevision;
    _invalidateFrames();
    _pendingSeekOperationId = revision;
    _record(
      BrightonPlaybackEventType.seekRequested,
      operationId: revision,
      position: _pendingSeek,
    );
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
          final target = _clampSeek(_pendingSeek!, player.value.duration);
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
            await _armFrames(target: target, operationId: operationId);
          }
          if (!_isCurrent(generation) || !identical(player, _vp)) return;
          if (revision != _seekRevision) continue;
          await player.seekTo(target);
          if (!_isCurrent(generation) || !identical(player, _vp)) return;
          _activeSeekTarget = null;
          _activeSeekOperationId = null;
          // A native seek may reapply the play state captured before its await.
          await _syncPlayIntent();
          if (_pendingSeek == null && revision == _seekRevision) {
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

  Future<void> preCache({bool downloadNow = true}) async {
    if (_disposed || _isLocalSource) return;
    await cacheAdapter.preCache(
      sourceUrl,
      headers: _headers,
      downloadNow: downloadNow,
    );
    if (!_disposed) await refreshCacheState();
  }

  Future<void> _startBackgroundDownloadSafely() async {
    final generation = _cacheGeneration;
    try {
      await downloadInBackground();
    } catch (error) {
      if (_disposed || generation != _cacheGeneration) return;
      _cacheState = BrightonVideoCacheState.error;
      _cacheStateError = error.toString();
      _notify();
    }
  }

  Future<void> downloadInBackground() {
    if (_disposed || _isLocalSource) return Future.value();
    final pending = _backgroundDownloadFuture;
    if (pending != null) return pending;
    late final Future<void> task;
    task = _downloadInBackground(_cacheGeneration).whenComplete(() {
      if (identical(_backgroundDownloadFuture, task)) {
        _backgroundDownloadFuture = null;
      }
    });
    _backgroundDownloadFuture = task;
    return task;
  }

  Future<void> _downloadInBackground(int generation) async {
    if (await isCached(checkFull: true)) {
      if (_disposed || generation != _cacheGeneration) return;
      _cacheState = BrightonVideoCacheState.fullCached;
      _cacheStateError = null;
      _notify();
      return;
    }
    if (_disposed || generation != _cacheGeneration) return;
    final partial = await isCached();
    if (_disposed || generation != _cacheGeneration) return;
    if (partial) {
      _cacheState = BrightonVideoCacheState.partialCached;
      _cacheStateError = null;
      _notify();
    }
    await cacheAdapter.downloadInBackground(sourceUrl, headers: _headers);
    if (!_disposed && generation == _cacheGeneration) await refreshCacheState();
  }

  Future<bool> isCached({bool checkFull = false}) {
    if (_disposed || _isLocalSource) return Future.value(false);
    return cacheAdapter
        .isCached(sourceUrl, headers: _headers, checkFull: checkFull)
        .timeout(const Duration(seconds: 3));
  }

  Future<void> refreshCacheState() {
    if (_disposed || _isLocalSource) return Future.value();
    final pending = _cacheRefreshFuture;
    if (pending != null) return pending;
    late final Future<void> task;
    task = _refreshCacheState(_cacheGeneration).whenComplete(() {
      if (identical(_cacheRefreshFuture, task)) _cacheRefreshFuture = null;
    });
    _cacheRefreshFuture = task;
    return task;
  }

  Future<void> _refreshCacheState(int generation) async {
    await Future<void>.value();
    if (_disposed || generation != _cacheGeneration) return;
    _cacheState = BrightonVideoCacheState.checking;
    _cacheStateError = null;
    _notify();
    try {
      final full = await isCached(checkFull: true);
      if (_disposed || generation != _cacheGeneration) return;
      final partial = !full && await isCached();
      if (_disposed || generation != _cacheGeneration) return;
      _cacheState = full
          ? BrightonVideoCacheState.fullCached
          : partial
          ? BrightonVideoCacheState.partialCached
          : BrightonVideoCacheState.notCached;
    } catch (error) {
      if (_disposed || generation != _cacheGeneration) return;
      _cacheState = BrightonVideoCacheState.error;
      _cacheStateError = error.toString();
    }
    _notify();
  }

  Future<void> removeCache({bool singleFile = false}) async {
    if (_disposed || _isLocalSource) return;
    _backgroundCacheTimer?.cancel();
    ++_cacheGeneration;
    _cacheRefreshFuture = null;
    await cancelBackgroundDownload();
    if (_disposed) return;
    await cacheAdapter.removeCache(sourceUrl, singleFile: singleFile);
    if (!_disposed) await refreshCacheState();
  }

  /// Explicit cancellation also affects downloads of the same URL in other players.
  Future<void> cancelBackgroundDownload() async {
    if (_disposed || _isLocalSource) return;
    _backgroundCacheTimer?.cancel();
    ++_cacheGeneration;
    _backgroundDownloadFuture = null;
    _cacheRefreshFuture = null;
    final adapter = cacheAdapter;
    if (adapter is VideoCacheDownloadControl) {
      await (adapter as VideoCacheDownloadControl).cancelDownloads(sourceUrl);
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _record(BrightonPlaybackEventType.disposed);
    _disposed = true;
    scheduleMicrotask(_presentation.dispose);
    final adapter = cacheAdapter;
    if (adapter is VideoCachePlaybackLease) {
      _adapterRelease = (adapter as VideoCachePlaybackLease)
          .releasePlayback()
          .catchError((Object error) {
            _releaseError = error;
          });
    }
    unawaited(_events.close());
    unawaited(_outputFrames.close());
    ++_generation;
    ++_cacheGeneration;
    _backgroundCacheTimer?.cancel();
    _notifyTimer?.cancel();
    _pendingSeek = null;
    _detachPlayer();
    for (final player in _ownedPlayers.toList()) {
      unawaited(_releasePlayer(player));
    }
    super.dispose();
  }

  BrightonVideoErrorType _classifyError(String raw) {
    final msg = raw.toLowerCase();

    if (msg.contains('timed out') || msg.contains('timeout')) {
      return BrightonVideoErrorType.timeout;
    }
    if (msg.contains('network connection was lost') ||
        msg.contains('socketexception') ||
        msg.contains('failed host lookup') ||
        msg.contains('connection reset') ||
        msg.contains('no route to host') ||
        msg.contains('network is unreachable')) {
      return BrightonVideoErrorType.network;
    }
    if (msg.contains('403') ||
        msg.contains('forbidden') ||
        msg.contains('permission') ||
        msg.contains('unauthorized') ||
        msg.contains('media access has expired') ||
        msg.contains('media request url has expired') ||
        msg.contains('not authorized') ||
        msg.contains('osstatus error -12660')) {
      return BrightonVideoErrorType.permission;
    }
    if (msg.contains('404') || msg.contains('not found')) {
      return BrightonVideoErrorType.notFound;
    }
    if (msg.contains('500') ||
        msg.contains('502') ||
        msg.contains('503') ||
        msg.contains('504') ||
        msg.contains('internal server error') ||
        msg.contains('bad gateway') ||
        msg.contains('service unavailable')) {
      return BrightonVideoErrorType.server;
    }
    if (msg.contains('unsupported') ||
        msg.contains('codec') ||
        msg.contains('format') ||
        msg.contains('decode')) {
      return BrightonVideoErrorType.unsupportedFormat;
    }
    if (msg.contains('source error') ||
        msg.contains('proxy') ||
        msg.contains('media player error')) {
      return BrightonVideoErrorType.sourceUnavailable;
    }
    return BrightonVideoErrorType.unknown;
  }

  String _toUserFriendlyMessage(BrightonVideoErrorType type) {
    switch (type) {
      case BrightonVideoErrorType.network:
        return '网络连接失败，无法正确加载视频';
      case BrightonVideoErrorType.permission:
        return '资源加载无权限，无法访问视频';
      case BrightonVideoErrorType.timeout:
        return '视频加载超时，请检查网络后重试';
      case BrightonVideoErrorType.notFound:
        return '视频资源不存在或已失效';
      case BrightonVideoErrorType.server:
        return '服务端异常，暂时无法加载视频';
      case BrightonVideoErrorType.unsupportedFormat:
        return '视频格式不受支持，无法播放';
      case BrightonVideoErrorType.sourceUnavailable:
        return '视频源暂不可用，请稍后重试';
      case BrightonVideoErrorType.unknown:
        return '视频加载失败，请稍后重试';
    }
  }
}

typedef JVideoController = BrightonVideoController;
