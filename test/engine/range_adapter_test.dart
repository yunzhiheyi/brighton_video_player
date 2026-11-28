import 'dart:io';

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import 'memory_transport.dart';

void main() {
  test(
    'eviction during an explicit download cannot report a complete cache',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'brighton-download-budget-',
      );
      final loader = Mp4RangeLoader(
        transport: MemoryTransport(total: 8),
        cache: FileSpanCache(root, maxStorageBytes: 4),
        maxRangeBytes: 4,
      );
      final proxy = _Proxy(loader);
      final adapter = RangeVideoCacheAdapter(
        source: memorySource(),
        loader: loader,
        proxy: proxy,
      );
      try {
        await expectLater(
          adapter.downloadInBackground(adapter.source.uri.toString()),
          throwsStateError,
        );
        expect(
          await adapter.isCached(
            adapter.source.uri.toString(),
            checkFull: true,
          ),
          isFalse,
        );
      } finally {
        await adapter.releasePlayback();
        await proxy.close();
        await loader.close();
        await root.delete(recursive: true);
      }
    },
  );
  test('prefetch windows must align with actual playback reads', () async {
    final loader = Mp4RangeLoader(
      transport: MemoryTransport(),
      maxRangeBytes: 8,
    );
    final proxy = _Proxy(loader);
    expect(
      () => RangeVideoCacheAdapter(
        source: memorySource(),
        loader: loader,
        proxy: proxy,
        preloadBytes: 4,
      ),
      throwsArgumentError,
    );
    await proxy.close();
    await loader.close();
  });
  late Directory root;
  late Mp4RangeLoader loader;
  late MemoryTransport transport;
  late _Proxy proxy;
  late RangeVideoCacheAdapter adapter;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('brighton-adapter-');
    transport = MemoryTransport();
    loader = Mp4RangeLoader(
      transport: transport,
      cache: FileSpanCache(root),
      maxRangeBytes: 4,
    );
    proxy = _Proxy(loader);
    adapter = RangeVideoCacheAdapter(
      source: memorySource(),
      loader: loader,
      proxy: proxy,
      preloadBytes: 4,
    );
  });
  tearDown(() async {
    await adapter.releasePlayback();
    await proxy.close();
    await loader.close();
    await root.delete(recursive: true);
  });
  test(
    'preload is bounded and optional; a native read consumes those exact cached bytes',
    () async {
      final url = adapter.source.uri.toString();
      await adapter.preCache(url, downloadNow: false);
      expect(transport.ranges, isEmpty);
      await adapter.preCache(url);
      expect(transport.transferred, 4);
      expect(await adapter.isCached(url), isTrue);
      expect(await adapter.isCached(url, checkFull: true), isFalse);
      final read = await ProgressiveRead.open(
        loader,
        adapter.source,
        rangeHeader: 'bytes=0-3',
      );
      expect(await read.stream.expand((e) => e).toList(), [0, 1, 2, 3]);
      expect(transport.ranges, hasLength(1));
    },
  );
  test(
    'explicit full download checks complete cache coverage and can be evicted then fetched again',
    () async {
      final url = adapter.source.uri.toString();
      await adapter.downloadInBackground(url);
      expect(transport.transferred, 20);
      expect(await adapter.isCached(url, checkFull: true), isTrue);
      await adapter.removeCache(url);
      expect(await adapter.isCached(url), isFalse);
      await adapter.preCache(url);
      expect(await adapter.isCached(url), isTrue);
    },
  );
  test(
    'route registration is shared and release revokes the controller route',
    () async {
      final url = adapter.source.uri.toString();
      final routes = await Future.wait([
        adapter.resolvePlayableUri(url),
        adapter.resolvePlayableUri(url),
      ]);
      expect(routes.first, routes.last);
      expect(proxy.registered, 1);
      await adapter.releasePlayback();
      expect(proxy.revoked, 1);
      await expectLater(adapter.preCache(url), throwsStateError);
    },
  );
  test(
    'credentials and source mismatches fail before proxy or cache access',
    () async {
      await expectLater(
        adapter.resolvePlayableUri('https://cdn.example/other.mp4'),
        throwsArgumentError,
      );
      await expectLater(
        adapter.resolvePlayableUri(
          adapter.source.uri.toString(),
          headers: {'Authorization': 'different'},
        ),
        throwsArgumentError,
      );
      expect(proxy.registered, 0);
      expect(transport.ranges, isEmpty);
      const credentials = {'Authorization': 'Bearer test'};
      expect(
        adapter.playbackHeaders(
          Uri.parse('http://127.0.0.1:1234/token/media.mp4'),
          credentials,
        ),
        isEmpty,
      );
      expect(
        adapter.playbackHeaders(adapter.source.uri, credentials),
        same(credentials),
      );
    },
  );
  test(
    'full download refuses unversioned sources and enforces an explicit byte budget',
    () async {
      final untrusted = RangeVideoCacheAdapter(
        source: memorySource(immutable: false),
        loader: loader,
        proxy: proxy,
        preloadBytes: 4,
      );
      await expectLater(
        untrusted.downloadInBackground(untrusted.source.uri.toString()),
        throwsUnsupportedError,
      );
      await expectLater(
        untrusted.preCache(untrusted.source.uri.toString()),
        throwsUnsupportedError,
      );
      final small = RangeVideoCacheAdapter(
        source: memorySource(),
        loader: loader,
        proxy: proxy,
        preloadBytes: 4,
        maxFullDownloadBytes: 10,
      );
      await expectLater(
        small.downloadInBackground(small.source.uri.toString()),
        throwsStateError,
      );
      expect(transport.transferred, 4);
      await untrusted.releasePlayback();
      await small.releasePlayback();
    },
  );
}

class _Proxy extends Mp4LoopbackProxy {
  _Proxy(super.loader);
  int registered = 0;
  int revoked = 0;
  @override
  Future<Uri> register(MediaSource source) async {
    registered++;
    return Uri.parse('http://127.0.0.1:1234/token/media.mp4');
  }

  @override
  void revoke(Uri uri) {
    revoked++;
  }
}
