import 'cache_adapter.dart';

/// Package-level bootstrap utilities.
class BrightonVideoBootstrap {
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
