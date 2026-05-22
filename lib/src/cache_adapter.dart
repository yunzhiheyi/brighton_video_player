import 'package:flutter_video_caching/flutter_video_caching.dart';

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

  Future<void> removeCache(
    String original, {
    bool singleFile = false,
  });
}

/// 基于 flutter_video_caching 的默认实现。
class FlutterVideoCacheAdapter implements VideoCacheAdapter {
  FlutterVideoCacheAdapter({this.useProxyForPlayback = true});

  static bool _globalInitialized = false;
  static Future<void>? _globalInitFuture;
  final bool useProxyForPlayback;

  Map<String, Object>? _toObjectHeaders(Map<String, String>? headers) {
    if (headers == null) return null;
    return headers.map((key, value) => MapEntry<String, Object>(key, value));
  }

  /// 全局初始化本地代理（幂等 + 并发去重）。
  static Future<void> ensureProxyInitialized() async {
    if (_globalInitialized) return;
    final inLight = _globalInitFuture;
    if (inLight != null) {
      await inLight;
      return;
    }
    _globalInitFuture = () async {
      await VideoProxy.init();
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
    );
  }

  @override
  Future<bool> isCached(
    String original, {
    Map<String, String>? headers,
    bool checkFull = false,
  }) async {
    await init();
    return VideoCaching.isCached(
      original,
      headers: _toObjectHeaders(headers),
      cacheSegments: checkFull ? 9999 : 2,
    );
  }

  @override
  Future<void> removeCache(
    String original, {
    bool singleFile = false,
  }) async {
    await init();
    await LruCacheSingleton().removeCacheByUrl(
      original,
      singleFile: singleFile,
    );
  }
}
