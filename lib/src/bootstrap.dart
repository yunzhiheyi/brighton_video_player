import 'cache_adapter.dart';

/// Package-level bootstrap utilities.
class BrightonVideoBootstrap {
  /// Kept as a compatibility no-op now that direct playback is the default and
  /// range/native caching adapters initialize per-controller or via explicit
  /// engine instances.
  static Future<void> restorePlaybackHints({
    BrightonVideoCacheConfig config = const BrightonVideoCacheConfig(),
  }) async {}

  /// Kept as a compatibility no-op now that the third-party global proxy has
  /// been retired in favor of [DirectVideoCacheAdapter] and [RangeVideoCacheAdapter].
  static Future<void> ensureInitialized({
    BrightonVideoCacheConfig config = const BrightonVideoCacheConfig(),
  }) async {}
}
