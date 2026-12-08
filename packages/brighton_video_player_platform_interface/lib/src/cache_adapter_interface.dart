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

/// Cache adapter boundary: the controller depends only on this abstraction.
abstract class VideoCacheAdapter {
  Future<void> init();

  /// Returns a playable URI (typically a local proxy or native cache URI).
  Future<Uri> resolvePlayableUri(
    String original, {
    Map<String, String>? headers,
    bool? preferProxy,
  });

  /// Pre-caches leading media data without blocking UI.
  Future<void> preCache(
    String original, {
    Map<String, String>? headers,
    bool downloadNow = true,
  });

  /// Downloads media in the background (supports play-while-downloading).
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
