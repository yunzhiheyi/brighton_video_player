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
}
