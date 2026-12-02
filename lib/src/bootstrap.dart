import 'cache_adapter.dart';

/// Package-level bootstrap utilities.
class BrightonVideoBootstrap {
  /// Load small advisory routing hints without starting the proxy or scanning
  /// media files. Call at host startup to enable cold-start auto cache routing.
  /// Later proxy initialization must use the same cache configuration.
  static Future<void> restorePlaybackHints({
    BrightonVideoCacheConfig config = const BrightonVideoCacheConfig(),
  }) => FlutterVideoCacheAdapter.restorePlaybackHints(config: config);

  /// Initialize local video proxy once at app startup.
  ///
  /// Recommended usage in `main()`:
  /// `WidgetsFlutterBinding.ensureInitialized();`
  /// `await BrightonVideoBootstrap.ensureInitialized();`
  static Future<void> ensureInitialized({
    BrightonVideoCacheConfig config = const BrightonVideoCacheConfig(),
  }) async {
    await FlutterVideoCacheAdapter.ensureProxyInitialized(config: config);
  }
}
