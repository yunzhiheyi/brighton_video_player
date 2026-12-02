import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player/src/playback_hint_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_video_caching/flutter_video_caching.dart';
import 'package:flutter_video_caching/ext/file_ext.dart';

class _Ready extends FlutterVideoCacheAdapter {
  @override
  Future<void> init() async {}
}

void main() {
  test(
    'startup restores header-scoped hints without opening a proxy and persists later misses',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'brighton-persist-hints-',
      );
      final media = Directory('${root.path}/media');
      const url = 'https://cdn.example/a.mp4?token=private';
      const headers = {'Authorization': 'Bearer secret'};
      final key = sha256
          .convert(
            utf8.encode(
              jsonEncode([
                url,
                ['Authorization', 'Bearer secret'],
              ]),
            ),
          )
          .toString();
      final name = sha256.convert(
        utf8.encode(media.absolute.uri.normalizePath().toString()),
      );
      final file = File('${media.parent.path}/brighton-hints-$name.json');
      final store = PlaybackHintStore(file, segmentBytes: 2000000);
      await store.save([key]);
      FileExt.cacheRootPath = media.path;
      VideoProxy.urlMatcherImpl = UrlMatcherDefault();
      final adapter = _Ready();
      try {
        expect(adapter.hasFullCacheHint(url, headers: headers), isFalse);
        await BrightonVideoBootstrap.restorePlaybackHints(
          config: BrightonVideoCacheConfig(cacheDir: media.path),
        );
        expect(adapter.hasFullCacheHint(url, headers: headers), isTrue);
        expect(
          adapter.hasFullCacheHint(url, headers: {'Authorization': 'other'}),
          isFalse,
        );
        // No local media was restored. The next real status check clears the hint.
        expect(
          await adapter.isCached(url, headers: headers, checkFull: true),
          isFalse,
        );
        expect(adapter.hasFullCacheHint(url, headers: headers), isFalse);
        final end = DateTime.now().add(const Duration(seconds: 2));
        while ((await store.load()).isNotEmpty &&
            DateTime.now().isBefore(end)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(await store.load(), isEmpty);
        expect(await file.readAsString(), isNot(contains('secret')));
        expect(await file.readAsString(), isNot(contains('cdn.example')));
      } finally {
        await LruCacheSingleton().memoryClear();
        await LruCacheSingleton().storageClear();
        await root.delete(recursive: true);
      }
    },
  );
  test(
    'checking more than 128 uncached videos does not evict restored full-cache hints',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'brighton-hint-eviction-',
      );
      final media = Directory('${root.path}/media');
      const hotUrl = 'https://cdn.example/hot.mp4';
      final hotKey = sha256
          .convert(utf8.encode(jsonEncode([hotUrl])))
          .toString();
      final name = sha256.convert(
        utf8.encode(media.absolute.uri.normalizePath().toString()),
      );
      final file = File('${media.parent.path}/brighton-hints-$name.json');
      final store = PlaybackHintStore(file, segmentBytes: 2000000);
      await store.save([hotKey]);
      FileExt.cacheRootPath = media.path;
      VideoProxy.urlMatcherImpl = UrlMatcherDefault();
      final adapter = _Ready();
      try {
        await BrightonVideoBootstrap.restorePlaybackHints(
          config: BrightonVideoCacheConfig(cacheDir: media.path),
        );
        expect(adapter.hasFullCacheHint(hotUrl), isTrue);
        for (var i = 0; i < 130; i++) {
          expect(
            await adapter.isCached(
              'https://cdn.example/miss-$i.mp4',
              checkFull: true,
            ),
            isFalse,
          );
        }
        expect(adapter.hasFullCacheHint(hotUrl), isTrue);
        expect(await store.load(), [hotKey]);
      } finally {
        await LruCacheSingleton().memoryClear();
        await LruCacheSingleton().storageClear();
        await root.delete(recursive: true);
      }
    },
  );
}
