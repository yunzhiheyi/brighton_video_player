import 'dart:io';
import 'dart:typed_data';

import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter_test/flutter_test.dart';

MediaSource _source({
  String scope = 'public',
  String version = 'v1',
  String token = 'one',
  String? etag = '"v1"',
  bool immutable = false,
  DateTime? accessExpiresAt,
  DateTime? requestExpiresAt,
}) => MediaSource(
  key: ResourceKey(
    tenant: 'demo',
    permissionScope: scope,
    contentId: 'video',
    assetVersion: version,
  ),
  uri: Uri.parse('https://cdn.example/video.mp4?token=$token'),
  expectedETag: etag,
  immutableVersion: immutable,
  accessExpiresAt: accessExpiresAt,
  requestExpiresAt: requestExpiresAt,
);

Future<void> _put(
  FileSpanCache cache,
  MediaSource source, {
  int start = 0,
  List<int> bytes = const [0, 1, 2, 3],
  String etag = '"v1"',
}) => cache.commit(
  source,
  RangeResponseInfo(
    range: ByteRange(start, start + bytes.length),
    totalLength: 100,
    rangeIgnored: false,
    etag: etag,
    mimeType: 'video/mp4',
  ),
  Uint8List.fromList(bytes),
);

void main() {
  late Directory root;
  late FileSpanCache cache;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('brighton-span-test-');
    cache = FileSpanCache(root, maxStorageBytes: 12, maxSpanBytes: 8);
  });
  tearDown(() async => root.delete(recursive: true));

  test(
    'committed bytes survive restart and support subranges and renewed URLs',
    () async {
      await _put(cache, _source());
      final restarted = FileSpanCache(root);
      final hit = await restarted.read(
        _source(token: 'renewed'),
        ByteRange(1, 3),
      );
      expect(hit!.bytes, [1, 2]);
      expect(hit.info.range, ByteRange(1, 3));
      expect(hit.info.totalLength, 100);
      expect(hit.info.mimeType, 'video/mp4');
    },
  );
  test('permission, version and validators isolate persisted spans', () async {
    await _put(cache, _source());
    for (final source in [
      _source(scope: 'private'),
      _source(version: 'v2'),
      _source(etag: '"v2"'),
    ]) {
      expect(await cache.read(source, ByteRange(0, 4)), isNull);
    }
  });
  test(
    'an expired request can use separately authorized cache bytes',
    () async {
      await _put(cache, _source());
      expect(
        (await cache.read(
          _source(requestExpiresAt: DateTime.utc(2000)),
          ByteRange(0, 4),
        ))!.bytes,
        [0, 1, 2, 3],
      );
      await expectLater(
        cache.read(
          _source(accessExpiresAt: DateTime.utc(2000)),
          ByteRange(0, 4),
        ),
        throwsA(isA<MediaAccessExpired>()),
      );
    },
  );
  test('unverified versions and partial writes never become hits', () async {
    final unverified = _source(etag: null);
    await _put(cache, unverified);
    expect(cache.entryCount, 0);
    expect(await cache.read(unverified, ByteRange(0, 4)), isNull);
    await cache.directory.create(recursive: true);
    final stem = '${_source().key.digest}-0-4-${'a' * 24}';
    await File('${cache.directory.path}/$stem.bin.tmp').writeAsBytes([1, 2]);
    await File('${cache.directory.path}/$stem.bin').writeAsBytes([1, 2, 3, 4]);
    final restarted = FileSpanCache(root);
    expect(await restarted.read(_source(), ByteRange(0, 4)), isNull);
    expect(await cache.directory.list().toList(), isEmpty);
  });
  test('same-size corruption is detected by checksum and removed', () async {
    await _put(cache, _source());
    final data = (await cache.directory.list().toList())
        .whereType<File>()
        .singleWhere((f) => f.path.endsWith('.bin'));
    await data.writeAsBytes([9, 9, 9, 9]);
    expect(await cache.read(_source(), ByteRange(0, 4)), isNull);
    expect(cache.entryCount, 0);
    expect(await data.exists(), isFalse);
  });
  test('truncation and corrupt metadata cannot survive restart', () async {
    await _put(cache, _source());
    final files = (await cache.directory.list().toList()).whereType<File>();
    await files.singleWhere((f) => f.path.endsWith('.bin')).writeAsBytes([0]);
    final restarted = FileSpanCache(root);
    expect(await restarted.read(_source(), ByteRange(0, 4)), isNull);
    expect(restarted.entryCount, 0);
    await files
        .singleWhere((f) => f.path.endsWith('.json'))
        .writeAsString('{broken');
    expect(await FileSpanCache(root).read(_source(), ByteRange(0, 4)), isNull);
  });
  test('quarantine survives restart and prevents later publication', () async {
    await _put(cache, _source());
    await cache.invalidate(_source().key);
    final restarted = FileSpanCache(root);
    await _put(restarted, _source());
    expect(restarted.entryCount, 0);
    expect(await restarted.read(_source(), ByteRange(0, 4)), isNull);
    await _put(restarted, _source(version: 'v2'));
    expect(
      (await restarted.read(_source(version: 'v2'), ByteRange(0, 4)))!.bytes,
      [0, 1, 2, 3],
    );
  });
  test('storage budget evicts least recently read spans', () async {
    for (final start in [0, 4, 8]) {
      await _put(cache, _source(), start: start);
    }
    await cache.read(_source(), ByteRange(0, 4));
    await _put(cache, _source(), start: 12);
    expect(cache.storedBytes, 12);
    expect(await cache.read(_source(), ByteRange(4, 8)), isNull);
    expect(await cache.read(_source(), ByteRange(0, 4)), isNotNull);
  });
  test('oversized, mismatched and invalid spans are not committed', () async {
    await expectLater(
      _put(cache, _source(), bytes: List.filled(9, 0)),
      throwsArgumentError,
    );
    await expectLater(
      _put(cache, _source(), etag: '"v2"'),
      throwsArgumentError,
    );
    expect(cache.entryCount, 0);
  });
  test(
    'superseding spans replace covered spans and concurrent commits serialize',
    () async {
      await Future.wait([
        _put(cache, _source()),
        _put(cache, _source(), start: 4),
      ]);
      await _put(cache, _source(), bytes: [0, 1, 2, 3, 4, 5, 6, 7]);
      expect(cache.entryCount, 1);
      expect(cache.storedBytes, 8);
      expect((await cache.read(_source(), ByteRange(2, 6)))!.bytes, [
        2,
        3,
        4,
        5,
      ]);
    },
  );
  test(
    'large spans commit and verify in background isolate with exact subrange slice',
    () async {
      final largeCache = FileSpanCache(
        root,
        maxStorageBytes: 256 * 1024,
        maxSpanBytes: 128 * 1024,
      );
      final payload = Uint8List.fromList(
        List.generate(80 * 1024, (i) => i % 251),
      );
      await largeCache.commit(
        _source(),
        RangeResponseInfo(
          range: ByteRange(0, payload.length),
          totalLength: payload.length,
          rangeIgnored: false,
          etag: '"v1"',
          mimeType: 'video/mp4',
        ),
        payload,
      );
      final hit = await largeCache.read(_source(), ByteRange(12345, 54321));
      expect(hit, isNotNull);
      expect(hit!.bytes, payload.sublist(12345, 54321));

      final data = (await largeCache.directory.list().toList())
          .whereType<File>()
          .singleWhere((f) => f.path.endsWith('.bin'));
      final corrupted = Uint8List.fromList(payload);
      corrupted[40000] ^= 0xff;
      await data.writeAsBytes(corrupted);
      expect(await largeCache.read(_source(), ByteRange(0, 1024)), isNull);
      expect(largeCache.entryCount, 0);
    },
  );
  test(
    'stats, pruneTo, pruneExpired, and clear manage disk cache safely',
    () async {
      await _put(cache, _source(version: 'v1'), start: 0);
      await _put(cache, _source(version: 'v2'), start: 0);
      await _put(cache, _source(version: 'v3'), start: 0);

      final restarted = FileSpanCache(
        root,
        maxStorageBytes: 12,
        maxSpanBytes: 8,
      );
      final s1 = await restarted.stats();
      expect(s1.storedBytes, 12);
      expect(s1.entryCount, 3);
      expect(s1.resourceCount, 3);
      expect(s1.utilization, 1.0);

      final freedPrune = await restarted.pruneTo(4);
      expect(freedPrune, 8);
      expect((await restarted.stats()).storedBytes, 4);

      final freedExpired = await restarted.pruneExpired(
        const Duration(minutes: 5),
        now: DateTime.now().add(const Duration(minutes: 10)),
      );
      expect(freedExpired, 4);
      expect((await restarted.stats()).entryCount, 0);

      await _put(restarted, _source(version: 'v4'), start: 0);
      await restarted.invalidate(_source(version: 'v5').key);
      expect((await restarted.stats()).quarantinedCount, 1);
      final freedClear = await restarted.clear(clearQuarantine: true);
      expect(freedClear, 4);
      final sFinal = await restarted.stats();
      expect(sFinal.storedBytes, 0);
      expect(sFinal.quarantinedCount, 0);
    },
  );
  test(
    'hasSpan checks presence without reading body and persists LRU recency across restarts',
    () async {
      final lruCache = FileSpanCache(
        root,
        maxStorageBytes: 8,
        maxSpanBytes: 8,
        lruPersistInterval: Duration.zero,
      );
      await _put(lruCache, _source(version: 'v1'), start: 0);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await _put(lruCache, _source(version: 'v2'), start: 0);

      final presence = await lruCache.hasSpan(
        _source(version: 'v1'),
        ByteRange(0, 4),
      );
      expect(presence, isNotNull);
      expect(presence!.totalLength, 100);
      expect(presence.length, 4);

      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(
        await lruCache.read(_source(version: 'v1'), ByteRange(0, 4)),
        isNotNull,
      );
      await lruCache.stats();

      final restarted = FileSpanCache(
        root,
        maxStorageBytes: 8,
        maxSpanBytes: 8,
      );
      await _put(restarted, _source(version: 'v3'), start: 0);
      expect(
        await restarted.hasSpan(_source(version: 'v2'), ByteRange(0, 4)),
        isNull,
      );
      expect(
        await restarted.hasSpan(_source(version: 'v1'), ByteRange(0, 4)),
        isNotNull,
      );
    },
  );
  test(
    'stitches overlapping and contiguous cached spans for arbitrary seek offsets and rejects gaps',
    () async {
      final stitchedCache = FileSpanCache(
        root,
        maxStorageBytes: 64,
        maxSpanBytes: 16,
      );
      // Partial probe prefix [0, 3) + unaligned mdat spans [2, 8) and [8, 14).
      await _put(stitchedCache, _source(), start: 0, bytes: [0, 1, 2]);
      await _put(stitchedCache, _source(), start: 2, bytes: [2, 3, 4, 5, 6, 7]);
      await _put(
        stitchedCache,
        _source(),
        start: 8,
        bytes: [8, 9, 10, 11, 12, 13],
      );

      // Probe 0..8 stitches [0, 3) + [2, 8).
      final head = await stitchedCache.read(_source(), ByteRange(0, 8));
      expect(head, isNotNull);
      expect(head!.bytes, [0, 1, 2, 3, 4, 5, 6, 7]);
      expect(head.info.range, ByteRange(0, 8));

      // Arbitrary seek 5..12 stitches [2, 8) + [8, 14).
      final seek = await stitchedCache.read(_source(), ByteRange(5, 12));
      expect(seek, isNotNull);
      expect(seek!.bytes, [5, 6, 7, 8, 9, 10, 11]);
      expect(
        await stitchedCache.hasSpan(_source(), ByteRange(5, 12)),
        isNotNull,
      );

      // Missing tail byte (14..16) is a gap -> cache miss.
      expect(await stitchedCache.read(_source(), ByteRange(10, 16)), isNull);
      expect(await stitchedCache.hasSpan(_source(), ByteRange(10, 16)), isNull);
    },
  );

  test(
    'verified hot-span reuse and in-flight coalescing avoid repeated 1MiB reads/hashes across 64KiB slices while preserving LRU cap, expiry, ETag and invalidation',
    () async {
      const spanSize = 1024 * 1024;
      const sliceSize = 64 * 1024;
      final hotCache = FileSpanCache(
        root,
        maxStorageBytes: 8 * spanSize,
        maxSpanBytes: spanSize,
        maxVerifiedHotSpans: 2,
      );
      final payload0 = Uint8List.fromList(
        List.generate(spanSize, (i) => (i * 31 + 7) & 0xff),
      );
      final payload1 = Uint8List.fromList(
        List.generate(spanSize, (i) => (i * 17 + 3) & 0xff),
      );
      final payload2 = Uint8List.fromList(
        List.generate(spanSize, (i) => (i * 13 + 5) & 0xff),
      );
      final src = _source();
      Future<void> commitSpan(int index, Uint8List data) => hotCache.commit(
        src,
        RangeResponseInfo(
          range: ByteRange(index * spanSize, (index + 1) * spanSize),
          totalLength: 3 * spanSize,
          rangeIgnored: false,
          etag: '"v1"',
          mimeType: 'video/mp4',
        ),
        data,
      );
      await commitSpan(0, payload0);
      await commitSpan(1, payload1);
      await commitSpan(2, payload2);

      // 1. Concurrent reads of the same 1MiB span coalesce into a single disk+SHA-256 verification.
      final concurrentHits = await Future.wait([
        hotCache.read(src, ByteRange(0, sliceSize)),
        hotCache.read(src, ByteRange(sliceSize, 2 * sliceSize)),
        hotCache.read(src, ByteRange(2 * sliceSize, 3 * sliceSize)),
      ]);
      expect(hotCache.debugDiskVerificationCount, 1);
      expect(concurrentHits[0]!.bytes, payload0.sublist(0, sliceSize));
      expect(
        concurrentHits[1]!.bytes,
        payload0.sublist(sliceSize, 2 * sliceSize),
      );
      expect(
        concurrentHits[2]!.bytes,
        payload0.sublist(2 * sliceSize, 3 * sliceSize),
      );

      // 2. 13 additional sequential 64KiB slices from the same 1MiB span reuse the verified hot span.
      for (var i = 3; i < 16; i++) {
        final start = i * sliceSize;
        final hit = await hotCache.read(
          src,
          ByteRange(start, start + sliceSize),
        );
        expect(hit, isNotNull);
        expect(hit!.bytes, payload0.sublist(start, start + sliceSize));
      }
      expect(hotCache.debugDiskVerificationCount, 1);
      expect(hotCache.debugHotSpanHitCount, 13);
      expect(hotCache.debugHotSpanCount, 1);

      // 3. LRU cap enforces maxVerifiedHotSpans == 2 across 3 distinct 1MiB spans.
      expect(
        (await hotCache.read(
          src,
          ByteRange(spanSize, spanSize + sliceSize),
        ))!.bytes,
        payload1.sublist(0, sliceSize),
      );
      expect(
        (await hotCache.read(
          src,
          ByteRange(2 * spanSize, 2 * spanSize + sliceSize),
        ))!.bytes,
        payload2.sublist(0, sliceSize),
      );
      expect(hotCache.debugHotSpanCount, 2);
      expect(hotCache.debugDiskVerificationCount, 3);

      // 4. Access expiry, ETag mismatch, and invalidation still reject hot-cached spans.
      await expectLater(
        hotCache.read(
          _source(accessExpiresAt: DateTime.utc(2000)),
          ByteRange(spanSize, spanSize + sliceSize),
        ),
        throwsA(isA<MediaAccessExpired>()),
      );
      expect(
        await hotCache.read(
          _source(etag: '"v2"'),
          ByteRange(spanSize, spanSize + sliceSize),
        ),
        isNull,
      );
      await hotCache.invalidate(src.key);
      expect(hotCache.debugHotSpanCount, 0);
      expect(
        await hotCache.read(src, ByteRange(spanSize, spanSize + sliceSize)),
        isNull,
      );
    },
  );

  test(
    'high-priority active cache verification preempts queued low-priority prefetch reads in hash worker',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'brighton-span-priority-',
      );
      addTearDown(() => root.delete(recursive: true));
      // Use maxVerifiedHotSpans: 0 so every read exercises the background SHA-256 worker,
      // and explicitly enable iOS active-read prioritization on desktop test hosts.
      final cache = FileSpanCache(
        root,
        maxVerifiedHotSpans: 0,
        prioritizeActiveReads: true,
      );
      const spanSize = 256 * 1024;
      const spanCount = 6;
      final totalLength = spanSize * spanCount;
      final prefetchSrc = _source(version: 'neighbor-7');
      final activeSrc = _source(version: 'active-8');

      for (var i = 0; i < spanCount; i++) {
        final range = ByteRange(i * spanSize, (i + 1) * spanSize);
        final info = RangeResponseInfo(
          range: range,
          totalLength: totalLength,
          rangeIgnored: false,
          etag: '"v1"',
          mimeType: 'video/mp4',
        );
        await cache.commit(
          prefetchSrc,
          info,
          Uint8List.fromList(
            List<int>.generate(spanSize, (j) => (i + j) % 251),
          ),
        );
      }
      final activeRange = ByteRange(0, spanSize);
      await cache.commit(
        activeSrc,
        RangeResponseInfo(
          range: activeRange,
          totalLength: totalLength,
          rangeIgnored: false,
          etag: '"v1"',
          mimeType: 'video/mp4',
        ),
        Uint8List.fromList(List<int>.generate(spanSize, (j) => (99 + j) % 251)),
      );

      // Launch 6 low-priority neighbor prefetch reads first so span 0 is in
      // flight and spans 1..5 sit in the low-priority worker queue.
      final completionOrder = <String>[];
      final lowFutures = <Future<CachedRange?>>[
        for (var i = 0; i < spanCount; i++)
          cache
              .readWithPriority(
                prefetchSrc,
                ByteRange(i * spanSize, (i + 1) * spanSize),
                highPriority: false,
              )
              .then((hit) {
                completionOrder.add('low-$i');
                return hit;
              }),
      ];
      // Immediately enqueue a high-priority active playback read behind them.
      final highFuture = cache
          .readWithPriority(activeSrc, activeRange, highPriority: true)
          .then((hit) {
            completionOrder.add('high-active');
            return hit;
          });

      final results = await Future.wait([...lowFutures, highFuture]);
      expect(results.every((r) => r != null), isTrue);
      // At most one already-in-flight low-priority job (or two if stat()
      // raced on the first pair) may finish ahead of high-active; it must
      // preempt the remaining queued low-priority prefetch burst.
      final highIndex = completionOrder.indexOf('high-active');
      expect(highIndex, greaterThanOrEqualTo(0));
      expect(highIndex, lessThan(spanCount));
    },
  );
}
