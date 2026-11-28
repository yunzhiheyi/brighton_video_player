import 'dart:convert';

import 'package:flutter_video_caching/flutter_video_caching.dart';

/// Global proxy limits. Configure once, before creating any players.
class BrightonVideoCacheConfig {
  const BrightonVideoCacheConfig({
    this.maxMemoryCacheSize = 32,
    this.maxStorageCacheSize = 512,
    this.maxConcurrentDownloads = 2,
    this.segmentSize = 2,
    this.cacheDir = '',
    this.logPrint = false,
  }) : assert(maxMemoryCacheSize > 0),
       assert(maxStorageCacheSize > 0),
       assert(maxConcurrentDownloads > 0),
       assert(segmentSize > 0);

  final int maxMemoryCacheSize;
  final int maxStorageCacheSize;
  final int maxConcurrentDownloads;
  final int segmentSize;
  final String cacheDir;
  final bool logPrint;
}

/// Optional capabilities, leaving existing custom cache adapters compatible.
abstract class VideoCacheLifecycleAdapter {
  Future<bool> recoverIfNeeded();
}

abstract class VideoCacheDownloadControl {
  /// Cancels tasks for this URL, including tasks shared by other players.
  Future<void> cancelDownloads(String original);
}

/// Optional, strictly local hint. Must not perform I/O or start downloads.
/// A stale hit is allowed: the controller still falls back to the origin.
abstract class VideoCachePlaybackHint {
  bool hasFullCacheHint(String original, {Map<String, String>? headers});
}

/// Per-controller playback routes, independent of shared disk-cache ownership.
abstract class VideoCachePlaybackLease {
  Future<void> releasePlayback();
}

abstract class VideoCachePlaybackHeaders {
  /// A local gateway may keep upstream credentials server-side, so the native
  /// player need not send them to a loopback listener.
  Map<String, String> playbackHeaders(
    Uri uri,
    Map<String, String> originHeaders,
  );
}

abstract class VideoCachePlaybackPolicy {
  /// Also checked for origin fallback so proxy errors cannot bypass expiry in
  /// an explicitly authorized media descriptor.
  void validatePlaybackUri(Uri uri);
}

/// 缓存适配层：控制器只依赖这个抽象，便于后续替换缓存实现。
abstract class VideoCacheAdapter {
  Future<void> init();

  /// 返回可播放的 URL（通常是本地代理 URL）。
  Future<Uri> resolvePlayableUri(
    String original, {
    Map<String, String>? headers,
    bool? preferProxy,
  });

  /// 预缓存：提前缓存，不阻塞 UI。
  Future<void> preCache(
    String original, {
    Map<String, String>? headers,
    bool downloadNow = true,
  });

  /// 后台下载：静默下载（支持边播边下）。
  Future<void> downloadInBackground(
    String original, {
    Map<String, String>? headers,
  });

  Future<bool> isCached(
    String original, {
    Map<String, String>? headers,
    bool checkFull = false,
  });

  Future<void> removeCache(String original, {bool singleFile = false});
}

/// 基于 flutter_video_caching 的默认实现。
class FlutterVideoCacheAdapter
    implements
        VideoCacheAdapter,
        VideoCacheLifecycleAdapter,
        VideoCacheDownloadControl,
        VideoCachePlaybackHint {
  FlutterVideoCacheAdapter({this.useProxyForPlayback = true});

  static bool _globalInitialized = false;
  static Future<void>? _globalInitFuture;
  static Future<bool>? _recoveryFuture;
  final bool useProxyForPlayback;
  static final _fullCacheHints = <String, bool>{};

  String _hintKey(String original, Map<String, String>? headers) {
    final names = headers?.keys.toList() ?? <String>[];
    names.sort();
    return jsonEncode([
      original,
      for (final name in names) [name, headers![name]],
    ]);
  }

  @override
  bool hasFullCacheHint(String original, {Map<String, String>? headers}) =>
      _fullCacheHints[_hintKey(original, headers)] ?? false;

  Map<String, Object>? _toObjectHeaders(Map<String, String>? headers) {
    if (headers == null) return null;
    return headers.map((key, value) => MapEntry<String, Object>(key, value));
  }

  /// 全局初始化本地代理（幂等 + 并发去重）。
  static Future<void> ensureProxyInitialized({
    BrightonVideoCacheConfig config = const BrightonVideoCacheConfig(),
  }) async {
    if (_globalInitialized) return;
    final inLight = _globalInitFuture;
    if (inLight != null) {
      await inLight;
      return;
    }
    _globalInitFuture = () async {
      await VideoProxy.init(
        maxMemoryCacheSize: config.maxMemoryCacheSize,
        maxStorageCacheSize: config.maxStorageCacheSize,
        maxConcurrentDownloads: config.maxConcurrentDownloads,
        segmentSize: config.segmentSize,
        cacheDir: config.cacheDir,
        logPrint: config.logPrint,
      );
      _globalInitialized = true;
    }();
    try {
      await _globalInitFuture;
    } finally {
      _globalInitFuture = null;
    }
  }

  @override
  Future<void> init() async {
    await ensureProxyInitialized();
  }

  @override
  Future<bool> recoverIfNeeded() {
    final pending = _recoveryFuture;
    if (pending != null) return pending;
    late final Future<bool> task;
    task = _recoverProxy().whenComplete(() {
      if (identical(_recoveryFuture, task)) _recoveryFuture = null;
    });
    _recoveryFuture = task;
    return task;
  }

  Future<bool> _recoverProxy() async {
    await init();
    if (await VideoProxy.isRunning()) return false;
    await VideoProxy.restart();
    return true;
  }

  @override
  Future<void> cancelDownloads(String original) async {
    if (!_globalInitialized) return;
    VideoProxy.downloadManager.cancelTaskAboutUrl(original);
  }

  @override
  Future<Uri> resolvePlayableUri(
    String original, {
    Map<String, String>? headers,
    bool? preferProxy,
  }) async {
    final useProxy = preferProxy ?? useProxyForPlayback;
    if (!useProxy) {
      return Uri.parse(original);
    }
    await init();
    return original.toLocalUri();
  }

  @override
  Future<void> preCache(
    String original, {
    Map<String, String>? headers,
    bool downloadNow = true,
  }) async {
    await init();
    await VideoCaching.precache(
      original,
      headers: _toObjectHeaders(headers),
      downloadNow: downloadNow,
    );
  }

  @override
  Future<void> downloadInBackground(
    String original, {
    Map<String, String>? headers,
  }) async {
    await init();
    await VideoCaching.precache(
      original,
      headers: _toObjectHeaders(headers),
      cacheSegments: 9999,
      downloadNow: true,
      priority: 0,
    );
  }

  @override
  Future<bool> isCached(
    String original, {
    Map<String, String>? headers,
    bool checkFull = false,
  }) async {
    await init();
    final cached = await VideoCaching.isCached(
      original,
      headers: _toObjectHeaders(headers),
      cacheSegments: checkFull ? 9999 : 2,
    );
    if (checkFull) {
      final key = _hintKey(original, headers);
      _fullCacheHints.remove(key);
      _fullCacheHints[key] = cached;
      if (_fullCacheHints.length > 128) {
        _fullCacheHints.remove(_fullCacheHints.keys.first);
      }
    }
    return cached;
  }

  @override
  Future<void> removeCache(String original, {bool singleFile = false}) async {
    _fullCacheHints.clear();
    await init();
    await LruCacheSingleton().removeCacheByUrl(
      original,
      singleFile: singleFile,
    );
  }
}
