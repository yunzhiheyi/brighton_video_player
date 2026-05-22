import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:video_player/video_player.dart';
import 'cache_adapter.dart';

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

enum BrightonPlaybackStrategy {
  auto,
  directOnly,
  proxyPreferred,
}

/// ================================
/// BrightonVideoController
/// ================================
///
/// 基于 flutter_video_caching + video_player 的视频控制器封装
///
/// 目标：
/// 1. 支持边播边缓存
/// 2. 支持预缓存 / 后台下载
/// 3. 支持代理失败自动回源
/// 4. 对 UI 提供统一、稳定的状态接口
///
class BrightonVideoController extends ChangeNotifier {
  /// 原始视频地址
  final String sourceUrl;

  /// 初始化完成后是否自动播放
  final bool autoPlay;

  /// 是否循环播放
  final bool loop;

  /// 播放和缓存时需要携带的 HTTP 头
  /// ⚠️ 播放与缓存必须完全一致，否则会产生两份缓存
  final Map<String, String>? httpHeaders;

  /// 自定义缓存标识
  /// 用于：同一 URL + 不同 Header 时区分缓存
  final String? customCacheId;
  final VideoCacheAdapter cacheAdapter;
  final bool enableBackgroundCaching;
  final BrightonPlaybackStrategy playbackStrategy;

  BrightonVideoController({
    required this.sourceUrl,
    this.autoPlay = false,
    this.loop = false,
    this.httpHeaders,
    this.customCacheId,
    this.enableBackgroundCaching = false,
    this.playbackStrategy = BrightonPlaybackStrategy.auto,
    VideoCacheAdapter? cacheAdapter,
  }) : cacheAdapter = cacheAdapter ?? FlutterVideoCacheAdapter();

  // ================================
  // 内部状态
  // ================================

  /// 当前使用的视频控制器
  VideoPlayerController? _vp;

  /// 保存监听器引用，便于后续 remove
  VoidCallback? _vpListener;

  /// 是否已完成初始化
  bool _initialized = false;

  /// 当前播放进度
  Duration _position = Duration.zero;

  /// 视频总时长
  Duration _duration = Duration.zero;

  /// 已缓冲区间
  List<DurationRange> _buffered = const [];

  /// 是否处于全屏模式
  bool _isFullscreen = false;
  String? _errorMessage;
  BrightonVideoErrorType _errorType = BrightonVideoErrorType.unknown;
  Uri? _resolvedPlaybackUri;
  BrightonVideoCacheState _cacheState = BrightonVideoCacheState.unknown;
  String? _cacheStateError;

  // ================================
  // 通知节流
  // ================================

  /// 上一次 notifyListeners 的时间
  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);

  /// 最小通知间隔（ms）
  static const int _notifyIntervalMs = 150;
  bool? _lastIsPlaying;

  // ================================
  // 代理失败兜底
  // ================================

  /// 是否已经执行过一次回源
  bool _didFallbackToOrigin = false;

  // ================================
  // 对外 Getter
  // ================================

  bool get isInitialized => _initialized;

  VideoPlayerController? get videoPlayerControllerOrNull => _vp;

  Duration get position => _position;

  Duration get duration => _duration;

  List<DurationRange> get buffered => _buffered;

  bool get isPlaying => (_vp?.value.isPlaying ?? false);

  bool get isFullscreen => _isFullscreen;
  bool get hasError => _errorMessage != null;
  BrightonVideoErrorType get errorType => _errorType;
  String get errorMessage => _toUserFriendlyMessage(_errorType);
  String get technicalErrorMessage =>
      _errorMessage ?? _vp?.value.errorDescription ?? 'Unknown video error';
  Uri? get resolvedPlaybackUri => _resolvedPlaybackUri;
  bool get isUsingLocalProxy {
    final uri = _resolvedPlaybackUri;
    if (uri == null) return false;
    return uri.host == '127.0.0.1' || uri.host == 'localhost';
  }

  BrightonVideoCacheState get cacheState => _cacheState;
  String? get cacheStateError => _cacheStateError;
  String get cacheStateText {
    switch (_cacheState) {
      case BrightonVideoCacheState.unknown:
        return 'UNKNOWN';
      case BrightonVideoCacheState.checking:
        return 'CHECKING';
      case BrightonVideoCacheState.notCached:
        return 'NOT_CACHED';
      case BrightonVideoCacheState.partialCached:
        return 'PARTIAL_CACHED';
      case BrightonVideoCacheState.fullCached:
        return 'FULL_CACHED';
      case BrightonVideoCacheState.error:
        return 'CACHE_ERROR';
    }
  }

  // -------------------------------
  // UI 常用状态封装
  // -------------------------------

  /// 是否正在缓冲
  bool get isBuffering => _vp?.value.isBuffering ?? false;

  /// 已缓冲到的最大时间点
  Duration get bufferedDuration {
    if (_buffered.isEmpty) return Duration.zero;
    return _buffered.last.end;
  }

  // ================================
  // Header 构建
  // ================================

  /// 统一构建 Headers
  Map<String, String> get _headers => <String, String>{
        if (httpHeaders != null) ...httpHeaders!,
        if (customCacheId != null) 'CUSTOM-CACHE-ID': customCacheId!,
      };

  void _setError(Object error, [StackTrace? stackTrace]) {
    _initialized = false;
    _errorMessage = error.toString();
    _errorType = _classifyError(_errorMessage!);
    debugPrint('BrightonVideoController error: $error');
    if (stackTrace != null) {
      debugPrintStack(stackTrace: stackTrace);
    }
    notifyListeners();
  }

  void _clearError({bool notify = true}) {
    if (_errorMessage == null) return;
    _errorMessage = null;
    _errorType = BrightonVideoErrorType.unknown;
    if (notify) {
      notifyListeners();
    }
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

  Future<void> _disposeCurrentController() async {
    final old = _vp;
    final oldListener = _vpListener;
    _vp = null;
    _vpListener = null;
    if (old != null && oldListener != null) {
      old.removeListener(oldListener);
    }
    if (old != null) {
      await old.dispose();
    }
  }

  // ================================
  // 初始化入口
  // ================================

  /// 使用本地代理 URL 创建播放器
  /// 代理支持：边播边缓存
  Future<void> initialize() async {
    final sw = Stopwatch()..start();
    int lastMs = 0;
    void logStep(String name) {
      final now = sw.elapsedMilliseconds;
      final delta = now - lastMs;
      lastMs = now;
      debugPrint(
          '[BrightonVideoController.init] $name | +${delta}ms | total=${now}ms');
    }

    await _disposeCurrentController();
    logStep('dispose_current_controller');
    _clearError(notify: false);
    _didFallbackToOrigin = false;
    _initialized = false;
    _position = Duration.zero;
    _duration = Duration.zero;
    _buffered = const [];
    _resolvedPlaybackUri = null;
    notifyListeners();
    logStep('reset_state_notify');
    try {
      debugPrint('BrightonVideoController route -> $sourceUrl');
      final bool shouldPreferProxy = await _shouldPreferProxyForPlayback();
      debugPrint(
          'BrightonVideoController strategy -> $playbackStrategy, preferProxy=$shouldPreferProxy');
      final Uri localUri = await cacheAdapter
          .resolvePlayableUri(
            sourceUrl,
            headers: _headers,
            preferProxy: shouldPreferProxy,
          )
          .timeout(
            const Duration(seconds: 2),
            onTimeout: () => Uri.parse(sourceUrl),
          );
      logStep('resolve_playable_uri');
      _resolvedPlaybackUri = localUri;
      debugPrint(
          'BrightonVideoController route 2: ${isUsingLocalProxy ? "proxy" : "direct"} -> $localUri');
      final vp = await _createControllerWithFallback(localUri);
      logStep('create_controller_with_fallback');

      // 挂载控制器
      await _replaceController(vp, isOrigin: false);
      logStep('replace_controller');

      if (autoPlay) {
        await play();
        logStep('autoplay');
      }

      _initialized = true;
      notifyListeners();
      logStep('set_initialized_notify');

      // 播放主链路就绪后，再异步触发后台缓存，避免启动阶段抢资源导致卡顿。
      if (enableBackgroundCaching) {
        unawaited(Future<void>.delayed(
          const Duration(seconds: 2),
          _startBackgroundDownloadSafely,
        ));
        logStep('schedule_background_cache');
      }
      unawaited(refreshCacheState());
      logStep('schedule_refresh_cache_state');
    } catch (e, s) {
      _initialized = false;
      _setError(e, s);
      logStep('initialize_failed');
    } finally {
      sw.stop();
      debugPrint(
          '[BrightonVideoController.init] finished | total=${sw.elapsedMilliseconds}ms');
    }
  }

  Future<bool> _shouldPreferProxyForPlayback() async {
    switch (playbackStrategy) {
      case BrightonPlaybackStrategy.directOnly:
        return false;
      case BrightonPlaybackStrategy.proxyPreferred:
        return true;
      case BrightonPlaybackStrategy.auto:
        try {
          // Auto mode: only prefer proxy when full cache is already available.
          final fullCached = await cacheAdapter
              .isCached(
                sourceUrl,
                headers: _headers,
                checkFull: true,
              )
              .timeout(const Duration(milliseconds: 700),
                  onTimeout: () => false);
          return fullCached;
        } catch (_) {
          return false;
        }
    }
  }

  Future<VideoPlayerController> _createControllerWithFallback(
      Uri preferredUri) async {
    final originUri = Uri.parse(sourceUrl);
    final bool isProxyPath =
        preferredUri.host == '127.0.0.1' || preferredUri.host == 'localhost';
    final Duration firstTimeout =
        isProxyPath ? const Duration(seconds: 3) : const Duration(seconds: 12);
    const Duration fallbackTimeout = Duration(seconds: 10);

    try {
      return await _createInitializedController(
        preferredUri,
        timeout: firstTimeout,
      );
    } catch (e, s) {
      debugPrint('Init preferred uri failed: $preferredUri, error: $e');
      debugPrintStack(stackTrace: s);
      if (preferredUri.toString() == originUri.toString()) {
        rethrow;
      }
      debugPrint(
          'Fallback to origin uri: $originUri, timeout: ${fallbackTimeout.inSeconds}s');
      return _createInitializedController(
        originUri,
        timeout: fallbackTimeout,
      );
    }
  }

  Future<VideoPlayerController> _createInitializedController(
    Uri uri, {
    required Duration timeout,
  }) async {
    final vp = VideoPlayerController.networkUrl(
      uri,
      httpHeaders: _headers,
      viewType: Platform.isAndroid
          ? VideoViewType.platformView
          : VideoViewType.textureView,
    );
    try {
      await vp.initialize().timeout(timeout);
      await vp.setLooping(loop);
      return vp;
    } catch (_) {
      await vp.dispose();
      rethrow;
    }
  }

  Future<void> _startBackgroundDownloadSafely() async {
    try {
      debugPrint('Background cache start: $sourceUrl');
      await downloadInBackground();
      debugPrint('Background cache done: $sourceUrl');
      await refreshCacheState();
    } catch (e, s) {
      debugPrint('Background cache failed: $e');
      debugPrintStack(stackTrace: s);
      _cacheState = BrightonVideoCacheState.error;
      _cacheStateError = e.toString();
      notifyListeners();
    }
  }

  Future<void> refreshCacheState() async {
    _cacheState = BrightonVideoCacheState.checking;
    _cacheStateError = null;
    notifyListeners();
    try {
      final partial = await isCached(checkFull: false);
      final full = await isCached(checkFull: true);
      if (full) {
        _cacheState = BrightonVideoCacheState.fullCached;
      } else if (partial) {
        _cacheState = BrightonVideoCacheState.partialCached;
      } else {
        _cacheState = BrightonVideoCacheState.notCached;
      }
      debugPrint(
          'Cache state => partial:$partial full:$full (${_cacheState.name})');
      notifyListeners();
    } catch (e) {
      _cacheState = BrightonVideoCacheState.error;
      _cacheStateError = e.toString();
      notifyListeners();
    }
  }

  // ================================
  // 监听器
  // ================================

  void _attachListener(VideoPlayerController vp, {required bool isOrigin}) {
    // 移除旧监听
    if (_vpListener != null && _vp != null) {
      _vp!.removeListener(_vpListener!);
    }

    _vp = vp;

    _vpListener = () async {
      try {
        final v = vp.value;
        if (!v.isInitialized) return;

        // 更新快照
        _position = v.position;
        _duration = v.duration;
        _buffered = v.buffered;

        if (v.hasError) {
          _errorMessage = v.errorDescription ?? 'Video playback failed';
          _errorType = _classifyError(_errorMessage!);
        }

        // 节流刷新 UI：但播放状态切换（如播放结束）要立即通知。
        final bool playingChanged = _lastIsPlaying != v.isPlaying;
        _lastIsPlaying = v.isPlaying;
        final now = DateTime.now();
        if (playingChanged ||
            now.difference(_lastNotify).inMilliseconds >= _notifyIntervalMs) {
          _lastNotify = now;
          notifyListeners();
        }

        // ============================
        // 代理失败兜底 → 回源
        // ============================

        if (!isOrigin && v.hasError && !_didFallbackToOrigin) {
          final desc = v.errorDescription ?? '';

          if (desc.contains('Source error') || desc.contains('proxy')) {
            _didFallbackToOrigin = true;

            final origin = VideoPlayerController.networkUrl(
              Uri.parse(sourceUrl),
              httpHeaders: _headers,
              viewType: Platform.isAndroid
                  ? VideoViewType.platformView
                  : VideoViewType.textureView, // Android可能会退到后台黑屏的情况
            );

            try {
              await origin.initialize();
              await origin.setLooping(loop);
              await _replaceController(origin, isOrigin: true);
            } catch (_) {
              // 忽略回源失败
            }
          }
        }
      } catch (e, s) {
        _setError(e, s);
      }
    };

    vp.addListener(_vpListener!);
  }

  // ================================
  // 更换控制器
  // ================================

  Future<void> _replaceController(
    VideoPlayerController next, {
    required bool isOrigin,
  }) async {
    final old = _vp;
    final oldListener = _vpListener;

    // 先挂新监听
    _attachListener(next, isOrigin: isOrigin);

    // 再释放旧控制器
    if (old != null) {
      if (oldListener != null) {
        old.removeListener(oldListener);
      }
      await old.dispose();
    }

    // 同步快照
    final v = next.value;
    _position = v.position;
    _duration = v.duration;
    _buffered = v.buffered;

    notifyListeners();
  }

  // ================================
  // 播放控制
  // ================================

  Future<void> play() async {
    final vp = _vp;
    if (vp == null || !vp.value.isInitialized) return;
    try {
      await vp.play();
    } catch (e, s) {
      _setError(e, s);
    }
  }

  Future<void> pause() async {
    final vp = _vp;
    if (vp == null || !vp.value.isInitialized) return;
    try {
      await vp.pause();
    } catch (e, s) {
      _setError(e, s);
    }
  }

  Future<void> seekTo(Duration d) async {
    final vp = _vp;
    if (vp == null || !vp.value.isInitialized) return;
    try {
      await vp.seekTo(d);
    } catch (e, s) {
      _setError(e, s);
    }
  }

  // ================================
  // 全屏控制
  // ================================

  void enterFullscreen() {
    if (_isFullscreen) return;
    _isFullscreen = true;
    notifyListeners();
  }

  void exitFullscreen() {
    if (!_isFullscreen) return;
    _isFullscreen = false;
    notifyListeners();
  }

  void toggleFullscreen() {
    _isFullscreen = !_isFullscreen;
    notifyListeners();
  }

  // ================================
  // 缓存相关 API
  // ================================

  /// 预缓存视频
  Future<void> preCache({bool downloadNow = true}) async {
    await cacheAdapter.preCache(
      sourceUrl,
      headers: _headers,
      downloadNow: downloadNow,
    );
  }

  /// 后台完整下载
  Future<void> downloadInBackground() async {
    final hasFullCache = await isCached(checkFull: true);
    if (hasFullCache) {
      _cacheState = BrightonVideoCacheState.fullCached;
      _cacheStateError = null;
      debugPrint('Background cache skipped: full cache already exists');
      notifyListeners();
      return;
    }

    final hasPartialCache = await isCached(checkFull: false);
    if (hasPartialCache) {
      _cacheState = BrightonVideoCacheState.partialCached;
      _cacheStateError = null;
      notifyListeners();
    }

    await cacheAdapter.downloadInBackground(
      sourceUrl,
      headers: _headers,
    );
  }

  /// 是否已缓存
  Future<bool> isCached({bool checkFull = false}) async {
    return cacheAdapter.isCached(
      sourceUrl,
      headers: _headers,
      checkFull: checkFull,
    );
  }

  /// 删除缓存
  Future<void> removeCache({bool singleFile = false}) async {
    await cacheAdapter.removeCache(
      sourceUrl,
      singleFile: singleFile,
    );
  }

  // ================================
  // 销毁
  // ================================

  @override
  void dispose() {
    if (_vpListener != null && _vp != null) {
      _vp!.removeListener(_vpListener!);
    }
    _vpListener = null;
    _vp?.dispose();
    super.dispose();
  }
}

typedef JVideoController = BrightonVideoController;
