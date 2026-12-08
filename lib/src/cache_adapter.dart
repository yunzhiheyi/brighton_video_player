import 'dart:async';

import 'package:brighton_video_player_platform_interface/brighton_video_player_platform_interface.dart';

export 'package:brighton_video_player_platform_interface/brighton_video_player_platform_interface.dart'
    show
        VideoCacheLifecycleAdapter,
        VideoCacheDownloadControl,
        VideoCachePlaybackHint,
        VideoCachePlaybackLease,
        VideoCachePlaybackHeaders,
        VideoCachePlaybackPolicy,
        VideoCacheAdapter;

/// Optional health probe implemented by local-proxy cache adapters so
/// [BrightonVideoController] can distinguish a broken/hung local proxy from a
/// healthy proxy actively waiting on a slow cold upstream origin.
abstract interface class VideoCacheProxyHealth {
  bool hasActiveUpstreamRequest(String original);

  /// Cumulative bytes received for [original] (cache + upstream), used to
  /// detect stalled/zero-progress reads before [initializationTimeout].
  int activeUpstreamBytes(String original);
}

/// Optional priority hint implemented by shared-loader cache adapters so
/// [BrightonFeedPrewarmPool] can elevate the active foreground item and
/// throttle paused neighbor streams sharing the same Range loader.
abstract interface class VideoCachePriorityAdapter {
  void setActivePlayback(bool active);
}

/// Global proxy / cache configuration retained for host compatibility.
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

/// Default dependency-free adapter that resolves media directly to its source
/// URI without starting any third-party local proxy.
///
/// For local Range caching and loopback proxy serving, pass [RangeVideoCacheAdapter]
/// or a platform-native cache adapter explicitly to [BrightonVideoController].
class DirectVideoCacheAdapter
    implements
        VideoCacheAdapter,
        VideoCacheLifecycleAdapter,
        VideoCacheDownloadControl,
        VideoCachePlaybackHint {
  const DirectVideoCacheAdapter();

  @override
  Future<void> init() async {}

  @override
  Future<bool> recoverIfNeeded() async => false;

  @override
  bool hasFullCacheHint(String original, {Map<String, String>? headers}) =>
      false;

  @override
  Future<Uri> resolvePlayableUri(
    String original, {
    Map<String, String>? headers,
    bool? preferProxy,
  }) async => Uri.parse(original);

  @override
  Future<bool> isCached(
    String original, {
    Map<String, String>? headers,
    bool checkFull = false,
  }) async => false;

  @override
  Future<void> preCache(
    String original, {
    Map<String, String>? headers,
    bool downloadNow = true,
  }) async {}

  @override
  Future<void> cancelDownloads(String original) async {}

  @override
  Future<void> downloadInBackground(
    String original, {
    Map<String, String>? headers,
  }) async {}

  @override
  Future<void> removeCache(String original, {bool singleFile = false}) async {}
}
