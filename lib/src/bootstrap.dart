import 'cache_adapter.dart';

/// Package-level bootstrap utilities.
class BrightonVideoBootstrap {
  /// Initialize local video proxy once at app startup.
  ///
  /// Recommended usage in `main()`:
  /// `WidgetsFlutterBinding.ensureInitialized();`
  /// `await BrightonVideoBootstrap.ensureInitialized();`
  static Future<void> ensureInitialized() async {
    await FlutterVideoCacheAdapter.ensureProxyInitialized();
  }
}
