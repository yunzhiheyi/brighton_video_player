import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('DirectVideoCacheAdapter', () {
    test('resolves original URI directly regardless of preferProxy', () async {
      const adapter = DirectVideoCacheAdapter();
      const source = 'https://cdn.example/video.mp4?token=abc';
      await adapter.init();
      expect(await adapter.recoverIfNeeded(), isFalse);
      expect(adapter.hasFullCacheHint(source), isFalse);
      expect(await adapter.isCached(source, checkFull: true), isFalse);
      expect(
        await adapter.resolvePlayableUri(source, preferProxy: true),
        Uri.parse(source),
      );
      expect(
        await adapter.resolvePlayableUri(source, preferProxy: false),
        Uri.parse(source),
      );
      await adapter.preCache(source);
      await adapter.downloadInBackground(source);
      await adapter.cancelDownloads(source);
      await adapter.removeCache(source, singleFile: true);
    });

    test('BrightonVideoController defaults to DirectVideoCacheAdapter', () {
      final controller = BrightonVideoController(
        sourceUrl: 'https://cdn.example/default.mp4',
      );
      addTearDown(controller.dispose);
      expect(controller.cacheAdapter, isA<DirectVideoCacheAdapter>());
      expect(controller.isUsingLocalProxy, isFalse);
    });

    test(
      'BrightonVideoBootstrap compatibility helpers complete cleanly',
      () async {
        await BrightonVideoBootstrap.restorePlaybackHints(
          config: const BrightonVideoCacheConfig(maxStorageCacheSize: 256),
        );
        await BrightonVideoBootstrap.ensureInitialized(
          config: const BrightonVideoCacheConfig(maxMemoryCacheSize: 64),
        );
      },
    );
  });
}
