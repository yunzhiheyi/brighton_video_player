import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import 'memory_transport.dart';

void main() {
  test(
    'HLS resource registration fails before binding or fetching media',
    () async {
      final loader = Mp4RangeLoader(transport: MemoryTransport());
      final proxy = Mp4LoopbackProxy(loader);
      final source = MediaSource(
        key: ResourceKey(
          tenant: 'test',
          permissionScope: 'public',
          contentId: 'hls',
          assetVersion: 'v1',
          resourceKind: 'hls',
        ),
        uri: Uri.parse('https://cdn.example/index.m3u8'),
      );
      try {
        await expectLater(proxy.register(source), throwsUnsupportedError);
      } finally {
        await proxy.close();
        await loader.close();
      }
    },
  );
  late MemoryTransport transport;
  late Mp4RangeLoader loader;
  setUp(() {
    transport = MemoryTransport();
    loader = Mp4RangeLoader(transport: transport, maxRangeBytes: 4);
  });
  tearDown(() async => loader.close());
  Future<List<int>> consume(ProgressiveRead read) =>
      read.stream.expand((e) => e).toList();
  test('a complete native read is streamed through bounded windows', () async {
    final read = await ProgressiveRead.open(loader, memorySource());
    expect(read.partial, isFalse);
    expect(read.length, 20);
    expect(await consume(read), List.generate(20, (i) => i));
    expect(transport.ranges, hasLength(5));
    expect(transport.ranges.every((e) => e.length <= 4), isTrue);
  });
  test('closed, open and suffix HTTP ranges keep exact byte offsets', () async {
    for (final entry in {
      'bytes=5-10': [5, 6, 7, 8, 9, 10],
      'bytes=17-': [17, 18, 19],
      'bytes=-3': [17, 18, 19],
      'bytes=18-999': [18, 19],
    }.entries) {
      final read = await ProgressiveRead.open(
        loader,
        memorySource(),
        rangeHeader: entry.key,
      );
      expect(read.partial, isTrue);
      expect(await consume(read), entry.value);
      expect(
        read.contentRange,
        'bytes ${entry.value.first}-${entry.value.last}/20',
      );
    }
  });
  test('invalid and multipart ranges never initiate upstream work', () async {
    for (final header in [
      'bytes=-',
      'bytes=9-2',
      'bytes=-0',
      'bytes=0-1,4-5',
      'items=0-1',
      'bytes=999999999999999999999999999-5',
      'bytes=0-9223372036854775807',
    ]) {
      await expectLater(
        ProgressiveRead.open(loader, memorySource(), rangeHeader: header),
        throwsA(isA<RangeNotSatisfiable>()),
      );
    }
    expect(transport.ranges, isEmpty);
  });
  test(
    'an offset beyond EOF returns 416 with the true object length',
    () async {
      await expectLater(
        ProgressiveRead.open(loader, memorySource(), rangeHeader: 'bytes=25-'),
        throwsA(
          isA<RangeNotSatisfiable>().having((e) => e.totalLength, 'total', 20),
        ),
      );
    },
  );
  test('cancellation while paused prevents fetching the next window', () async {
    final read = await ProgressiveRead.open(loader, memorySource());
    final first = Completer<void>();
    late StreamSubscription<List<int>> sub;
    sub = read.stream.listen((chunk) {
      sub.pause();
      first.complete();
    });
    await first.future;
    read.cancel();
    await sub.cancel();
    expect(transport.ranges, hasLength(1));
  });
  test(
    'explicit cancellation owns an outstanding progressive stream error',
    () async {
      final body = StreamController<List<int>>();
      await loader.close();
      transport = MemoryTransport(
        handler: (_) => RawRangeResponse(
          statusCode: 206,
          headers: {
            'content-range': 'bytes 0-3/20',
            'content-length': '4',
            'etag': '"v1"',
          },
          body: body.stream,
        ),
      );
      loader = Mp4RangeLoader(transport: transport, maxRangeBytes: 4);
      final read = await ProgressiveRead.open(loader, memorySource());
      final consuming = read.stream.expand((chunk) => chunk).toList();
      await Future<void>.delayed(Duration.zero);
      read.cancel();
      expect(await consuming, isEmpty);
      expect(loader.activeLeases, 0);
      await body.close();
    },
  );
  test(
    'loader cancellation still fails a progressive read owned by a consumer',
    () async {
      final body = StreamController<List<int>>();
      await loader.close();
      transport = MemoryTransport(
        handler: (_) => RawRangeResponse(
          statusCode: 206,
          headers: {
            'content-range': 'bytes 0-3/20',
            'content-length': '4',
            'etag': '"v1"',
          },
          body: body.stream,
        ),
      );
      loader = Mp4RangeLoader(transport: transport, maxRangeBytes: 4);
      final read = await ProgressiveRead.open(loader, memorySource());
      final failed = expectLater(
        consume(read),
        throwsA(isA<RangeRequestCancelled>()),
      );
      await Future<void>.delayed(Duration.zero);
      await loader.close();
      await failed;
      await body.close();
    },
  );
  test(
    'an unconsumed HEAD-style read cancels without downloading its body',
    () async {
      final read = await ProgressiveRead.open(loader, memorySource());
      read.cancel();
      await Future<void>.delayed(Duration.zero);
      expect(transport.transferred, 0);
      expect(loader.activeLeases, 0);
    },
  );
  test(
    'later window errors terminate instead of silently completing a video',
    () async {
      await loader.close();
      transport = MemoryTransport(
        handler: (range) => RawRangeResponse(
          statusCode: range.start == 0 ? 206 : 500,
          headers: {'content-range': 'bytes 0-3/20', 'content-length': '4'},
          body: Stream.value([0, 1, 2, 3]),
        ),
      );
      loader = Mp4RangeLoader(transport: transport, maxRangeBytes: 4);
      final read = await ProgressiveRead.open(loader, memorySource());
      await expectLater(consume(read), throwsA(isA<RangeProtocolException>()));
    },
  );
  test(
    'expired idle proxy routes are reclaimed before enforcing maxRoutes',
    () async {
      var now = DateTime.utc(2026, 1, 1, 12);
      final clockedLoader = Mp4RangeLoader(
        transport: transport,
        now: () => now,
      );
      final proxy = Mp4LoopbackProxy(clockedLoader, maxRoutes: 1);
      try {
        await proxy.register(
          MediaSource(
            key: ResourceKey(
              tenant: 'test',
              permissionScope: 'public',
              contentId: 'v1',
              assetVersion: 'v1',
            ),
            uri: Uri.parse('https://cdn.example/v1.mp4'),
            accessExpiresAt: now.add(const Duration(seconds: 5)),
          ),
        );
        now = now.add(const Duration(seconds: 10));
        final nextRoute = await proxy.register(
          MediaSource(
            key: ResourceKey(
              tenant: 'test',
              permissionScope: 'public',
              contentId: 'v2',
              assetVersion: 'v1',
            ),
            uri: Uri.parse('https://cdn.example/v2.mp4'),
            accessExpiresAt: now.add(const Duration(seconds: 5)),
          ),
        );
        expect(nextRoute.path, endsWith('/media.mp4'));
      } finally {
        await proxy.close();
        await clockedLoader.close();
      }
    },
  );
  test(
    'large single-block reads yield <= 64 KiB slices so aborted MP4 probes stop before fetching subsequent ranges',
    () async {
      const blockSize = 128 * 1024;
      final payload = Uint8List.fromList(
        List<int>.generate(blockSize * 2, (i) => i & 0xff),
      );
      final largeTransport = MemoryTransport(bytes: payload);
      final largeLoader = Mp4RangeLoader(
        transport: largeTransport,
        maxRangeBytes: blockSize,
      );
      try {
        final read = await ProgressiveRead.open(largeLoader, memorySource());
        final receivedSizes = <int>[];
        final firstChunk = Completer<void>();
        late StreamSubscription<List<int>> sub;
        sub = read.stream.listen((chunk) {
          receivedSizes.add(chunk.length);
          if (!firstChunk.isCompleted) {
            sub.pause();
            firstChunk.complete();
          }
        });
        await firstChunk.future;
        read.cancel();
        await sub.cancel();
        expect(receivedSizes, [64 * 1024]);
        expect(largeTransport.ranges, hasLength(1));
      } finally {
        await largeLoader.close();
      }
    },
  );
  test(
    'loopback proxy disables keep-alive and never returns 503 to active rapid probe-abort and moov-seek cycles when a non-active neighbor holds a slot',
    () async {
      const totalBytes = 256 * 1024;
      const moovOffset = totalBytes - 1024;
      final payload = Uint8List.fromList(
        List<int>.generate(totalBytes, (i) => (i * 13 + 7) & 0xff),
      );
      final item7Source = MediaSource(
        key: ResourceKey(
          tenant: 'test',
          permissionScope: 'public',
          contentId: 'item7',
          assetVersion: 'v1',
        ),
        uri: Uri(scheme: 'https', host: 'cdn.example', path: '/item7.mp4'),
      );
      final item8Source = MediaSource(
        key: ResourceKey(
          tenant: 'test',
          permissionScope: 'public',
          contentId: 'item8',
          assetVersion: 'v1',
        ),
        uri: Uri(scheme: 'https', host: 'cdn.example', path: '/item8.mp4'),
      );
      final rangeTransport = MemoryTransport(bytes: payload);
      final rangeLoader = Mp4RangeLoader(
        transport: rangeTransport,
        maxRangeBytes: 128 * 1024,
      );
      rangeLoader.setActiveResource(item7Source.key);
      // Tight maxRequests=2 to deterministically verify slot release + eviction.
      final proxy = Mp4LoopbackProxy(rangeLoader, maxRequests: 2);
      final client = HttpClient();
      try {
        final uri7 = await proxy.register(item7Source);
        final uri8 = await proxy.register(item8Source);

        // Non-active neighbor opens a paused GET holding 1 loopback slot.
        final req8 = await client.getUrl(uri8);
        req8.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
        final resp8 = await req8.close();
        expect(resp8.statusCode, 206);
        expect(resp8.persistentConnection, isFalse);
        final sub8 = resp8.listen((_) {}, onError: (Object _) {});
        sub8.pause();

        // Run 4 rapid cycles of probe (bytes=0-, abort after first slice) ->
        // immediate EOF moov seek (bytes=moovOffset-) -> mdat open (bytes=40-).
        for (var round = 0; round < 4; round++) {
          final probeReq = await client.getUrl(uri7);
          probeReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
          final probeResp = await probeReq.close();
          expect(probeResp.statusCode, 206);
          expect(probeResp.persistentConnection, isFalse);
          final probeFirst = Completer<void>();
          late StreamSubscription<List<int>> probeSub;
          probeSub = probeResp.listen((_) {
            if (!probeFirst.isCompleted) probeFirst.complete();
          }, onError: (Object _) {});
          await probeFirst.future;
          await probeSub.cancel();

          final moovReq = await client.getUrl(uri7);
          moovReq.headers.set(HttpHeaders.rangeHeader, 'bytes=$moovOffset-');
          final moovResp = await moovReq.close();
          expect(moovResp.statusCode, 206);
          expect(moovResp.persistentConnection, isFalse);
          final moovBytes = await moovResp.expand((b) => b).toList();
          expect(moovBytes, payload.sublist(moovOffset));

          final mdatReq = await client.getUrl(uri7);
          mdatReq.headers.set(HttpHeaders.rangeHeader, 'bytes=40-103');
          final mdatResp = await mdatReq.close();
          expect(mdatResp.statusCode, 206);
          expect(mdatResp.persistentConnection, isFalse);
          final mdatBytes = await mdatResp.expand((b) => b).toList();
          expect(mdatBytes, payload.sublist(40, 104));
        }

        await sub8.cancel();
      } finally {
        client.close(force: true);
        await proxy.close();
        await rangeLoader.close();
      }
    },
  );
  test(
    'preempted non-active remote prefetch yields to cached active bursts without slot starvation and resumes its committed HTTP 206 stream cleanly',
    () async {
      const blockSize = 16 * 1024;
      const item7Total = blockSize * 6;
      const item8Total = blockSize * 3;
      const item7MoovOffset = item7Total - 512;
      final item7Payload = Uint8List.fromList(
        List<int>.generate(item7Total, (i) => (i * 7 + 3) & 0xff),
      );
      final item8Payload = Uint8List.fromList(
        List<int>.generate(item8Total, (i) => (i * 11 + 5) & 0xff),
      );
      final item7Source = MediaSource(
        key: ResourceKey(
          tenant: 'test',
          permissionScope: 'public',
          contentId: 'item7-cached',
          assetVersion: 'v1',
        ),
        uri: Uri(scheme: 'https', host: 'cdn.example', path: '/item7.mp4'),
      );
      final item8Source = MediaSource(
        key: ResourceKey(
          tenant: 'test',
          permissionScope: 'public',
          contentId: 'item8-remote',
          assetVersion: 'v1',
        ),
        uri: Uri(scheme: 'https', host: 'cdn.example', path: '/item8.mp4'),
      );

      final spanCache = _MemorySpanCache();
      spanCache.seedFull(item7Source.key, item7Payload, etag: '"item7-v1"');

      final remoteTransport = _SlowCancelRemoteTransport(
        payloadByDigest: {item8Source.key.digest: item8Payload},
        cancelSettleDelay: const Duration(milliseconds: 220),
        pauseSecondChunk: true,
      );
      final rangeLoader = Mp4RangeLoader(
        transport: remoteTransport,
        cache: spanCache,
        maxConcurrent: 2,
        maxRangeBytes: blockSize,
        prefetchYieldCooldown: const Duration(milliseconds: 300),
      );
      final proxy = Mp4LoopbackProxy(rangeLoader);
      final client = HttpClient();
      try {
        final uri7 = await proxy.register(item7Source);
        final uri8 = await proxy.register(item8Source);

        // Start with item 8 active so its HTTP 206 stream is committed and
        // mid-way through block 1 (matching #8 streaming 69206016..70254591).
        rangeLoader.setActiveResource(item8Source.key);
        proxy.setActiveResource(item8Source.key);
        final req8 = await client.getUrl(uri8);
        req8.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
        final resp8 = await req8.close();
        expect(resp8.statusCode, 206);
        final item8Bytes = <int>[];
        final item8Done = Completer<void>();
        item8Done.future.ignore();
        final item8Sub = resp8.listen(
          item8Bytes.addAll,
          onDone: () {
            if (!item8Done.isCompleted) item8Done.complete();
          },
          onError: (Object error, StackTrace stack) {
            if (!item8Done.isCompleted) item8Done.completeError(error, stack);
          },
        );

        // Wait until item 8 has streamed block 0 and partial block 1 and is
        // parked mid-response on its remote chunk.
        await remoteTransport.secondChunkPartialDelivered.future.timeout(
          const Duration(seconds: 2),
        );

        // Swipe back to cached item 7.
        proxy.setActiveResource(item7Source.key);
        rangeLoader.setActiveResource(item7Source.key);
        final opensBeforeBurst = remoteTransport.openCountFor(
          item8Source.key.digest,
        );
        final item8Preempted = rangeLoader.events
            .any(
              (event) =>
                  event.resourceDigest == item8Source.key.digest &&
                  event.priority == RangePriority.prefetch &&
                  event.type == RangeLoadEventType.cancelled,
            )
            .timeout(const Duration(seconds: 2));
        item8Preempted.ignore();

        // Run a Media3-like cached revisit burst on item 7:
        // full scan from 0 + EOF moov seek + mdat reopen from 40.
        for (var round = 0; round < 2; round++) {
          final headReq = await client.getUrl(uri7);
          headReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
          final headResp = await headReq.close();
          expect(headResp.statusCode, 206);
          final headData = await headResp.expand((b) => b).toList();
          expect(headData, item7Payload);

          final moovReq = await client.getUrl(uri7);
          moovReq.headers.set(
            HttpHeaders.rangeHeader,
            'bytes=$item7MoovOffset-',
          );
          final moovResp = await moovReq.close();
          expect(moovResp.statusCode, 206);
          final moovData = await moovResp.expand((b) => b).toList();
          expect(moovData, item7Payload.sublist(item7MoovOffset));

          final mdatReq = await client.getUrl(uri7);
          mdatReq.headers.set(HttpHeaders.rangeHeader, 'bytes=40-');
          final mdatResp = await mdatReq.close();
          expect(mdatResp.statusCode, 206);
          final mdatData = await mdatResp.expand((b) => b).toList();
          expect(mdatData, item7Payload.sublist(40));
        }

        final opensDuringBurst =
            remoteTransport.openCountFor(item8Source.key.digest) -
            opensBeforeBurst;
        // The two old reads may still occupy both slots at the instant of the
        // swipe. Verify that the neighbor yields without repeatedly reopening
        // while the cache serves the active item, independent of socket timing.
        expect(await item8Preempted, isTrue);
        expect(
          remoteTransport.openCountFor(item7Source.key.digest),
          0,
          reason: 'Fully cached active item must not hit remote origin',
        );
        expect(
          opensDuringBurst,
          lessThanOrEqualTo(1),
          reason:
              'Preempted non-active remote prefetch must yield instead of thrashing the same range',
        );

        // Allow item 8's remote chunks to complete without pausing and verify
        // its already-committed HTTP 206 stream resumes and finishes intact.
        remoteTransport.pauseSecondChunk = false;
        remoteTransport.releasePausedChunks();
        await item8Done.future.timeout(const Duration(seconds: 3));
        await item8Sub.cancel();
        expect(item8Bytes, item8Payload);
      } finally {
        client.close(force: true);
        await proxy.close();
        await rangeLoader.close();
      }
    },
  );

  test(
    'repeated neighbor ProgressiveRead.open preemptions never leak leases or return 502 on cached moov-at-EOF probe-seek-reopen cycles',
    () async {
      const blockSize = 32 * 1024;
      const totalBytes = blockSize * 4;
      const moovOffset = totalBytes - 1024;
      final item7Payload = _buildMoovAtEofMp4(
        totalBytes: totalBytes,
        moovOffset: moovOffset,
      );
      final item7Source = MediaSource(
        key: ResourceKey(
          tenant: 'test',
          permissionScope: 'public',
          contentId: 'item7-moov-eof',
          assetVersion: 'v1',
        ),
        uri: Uri(scheme: 'https', host: 'cdn.example', path: '/item7-eof.mp4'),
      );
      final item8Source = MediaSource(
        key: ResourceKey(
          tenant: 'test',
          permissionScope: 'public',
          contentId: 'item8-opening',
          assetVersion: 'v1',
        ),
        uri: Uri(scheme: 'https', host: 'cdn.example', path: '/item8-open.mp4'),
      );

      final spanCache = _MemorySpanCache();
      spanCache.seedFull(item7Source.key, item7Payload, etag: '"item7-eof-v1"');

      // Neighbor item 8 stalls before response headers so every active seek on
      // item 7 preempts ProgressiveRead.open before headers arrive.
      final stalledTransport = _StalledHeaderTransport();
      final rangeLoader = Mp4RangeLoader(
        transport: stalledTransport,
        cache: spanCache,
        maxConcurrent: 1,
        maxLeases: 3,
        maxRangeBytes: blockSize,
        prefetchYieldCooldown: const Duration(milliseconds: 5),
      );
      final proxy = Mp4LoopbackProxy(rangeLoader);
      final client = HttpClient();
      try {
        final uri7 = await proxy.register(item7Source);
        final uri8 = await proxy.register(item8Source);
        rangeLoader.setActiveResource(item7Source.key);
        proxy.setActiveResource(item7Source.key);

        // Start a non-active neighbor loopback GET whose ProgressiveRead.open
        // will be preempted repeatedly across > maxLeases cycles.
        final item8Req = await client.getUrl(uri8);
        item8Req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
        final item8RespFuture = item8Req.close();
        item8RespFuture.ignore();

        Future<void> runMoovAtEofCycle() async {
          // 1. Open from byte 0, read first bytes (ftyp + 64-bit mdat header),
          //    and abort the stream just like Media3 Mp4Extractor.
          final probeReq = await client.getUrl(uri7);
          probeReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
          final probeResp = await probeReq.close();
          expect(probeResp.statusCode, 206);
          final firstSlice = Completer<void>();
          late StreamSubscription<List<int>> probeSub;
          probeSub = probeResp.listen((_) {
            if (!firstSlice.isCompleted) firstSlice.complete();
          }, onError: (Object _) {});
          await firstSlice.future;
          await probeSub.cancel();

          // 2. Immediately seek to EOF moov; must never fail with HTTP 502.
          final moovReq = await client.getUrl(uri7);
          moovReq.headers.set(HttpHeaders.rangeHeader, 'bytes=$moovOffset-');
          final moovResp = await moovReq.close();
          expect(moovResp.statusCode, 206);
          final moovBytes = await moovResp.expand((b) => b).toList();
          expect(moovBytes, item7Payload.sublist(moovOffset));

          // 3. Open mdat payload at offset 40.
          final mdatReq = await client.getUrl(uri7);
          mdatReq.headers.set(HttpHeaders.rangeHeader, 'bytes=40-103');
          final mdatResp = await mdatReq.close();
          expect(mdatResp.statusCode, 206);
          final mdatBytes = await mdatResp.expand((b) => b).toList();
          expect(mdatBytes, item7Payload.sublist(40, 104));
        }

        // Trigger 6 preemptions of neighbor item 8 (> maxLeases = 3) before
        // running cached item 7 moov-at-EOF cycles.
        for (var round = 0; round < 6; round++) {
          await stalledTransport.waitForOpenCount(round + 1);
          await runMoovAtEofCycle();
        }

        // Simulate a same-proxy reopen on item 7 right after the preemption
        // storm; it must still resolve moov cleanly with HTTP 206.
        await runMoovAtEofCycle();

        proxy.revoke(uri8);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(rangeLoader.activeLeases, 0);
      } finally {
        client.close(force: true);
        await proxy.close();
        await rangeLoader.close();
      }
    },
  );

  test(
    'reopening bytes=0- serves a cached header prefix without upstream fetches and seamlessly continues from origin if read past the prefix',
    () async {
      const blockSize = 64 * 1024;
      const totalBytes = blockSize * 2;
      const prefixBytes = 8 * 1024;
      final payload = Uint8List.fromList(
        List<int>.generate(totalBytes, (i) => (i * 29 + 11) & 0xff),
      );
      final source = MediaSource(
        key: ResourceKey(
          tenant: 'test',
          permissionScope: 'public',
          contentId: 'cached-header-prefix',
          assetVersion: 'v1',
        ),
        uri: Uri(scheme: 'https', host: 'cdn.example', path: '/prefix.mp4'),
        expectedETag: '"v1"',
      );
      final tempDir = await Directory.systemTemp.createTemp(
        'brighton-prefix-test-',
      );
      final cache = FileSpanCache(tempDir, maxSpanBytes: blockSize);
      final rangeTransport = MemoryTransport(bytes: payload);
      final rangeLoader = Mp4RangeLoader(
        transport: rangeTransport,
        cache: cache,
        maxRangeBytes: blockSize,
      );
      try {
        // Seed only a 2-byte probe first: must NOT split bytes=0- into a 2-byte
        // chunk (below the 4 KiB header threshold).
        await cache.commit(
          source,
          RangeResponseInfo(
            range: ByteRange(0, 2),
            totalLength: totalBytes,
            rangeIgnored: false,
            etag: '"v1"',
            mimeType: 'video/mp4',
          ),
          Uint8List.sublistView(payload, 0, 2),
        );
        expect(await cache.cachedPrefixEnd(source, ByteRange(0, blockSize)), 2);

        // Seed a persisted header prefix (e.g. from an earlier cancelled
        // 0..1MiB probe before seeking to midpoint).
        await cache.commit(
          source,
          RangeResponseInfo(
            range: ByteRange(0, prefixBytes),
            totalLength: totalBytes,
            rangeIgnored: false,
            etag: '"v1"',
            mimeType: 'video/mp4',
          ),
          Uint8List.sublistView(payload, 0, prefixBytes),
        );
        expect(
          await cache.cachedPrefixEnd(source, ByteRange(0, blockSize)),
          prefixBytes,
        );

        // 1. Reopen bytes=0- and cancel right after reading the cached header
        //    (simulating AVPlayer parsing moov and immediately seeking to midpoint).
        final headerRead = await ProgressiveRead.open(
          rangeLoader,
          source,
          rangeHeader: 'bytes=0-',
        );
        expect(headerRead.length, totalBytes);
        expect(
          headerRead.contentRange,
          'bytes 0-${totalBytes - 1}/$totalBytes',
        );
        final receivedHeader = <int>[];
        final gotHeader = Completer<void>();
        late StreamSubscription<List<int>> sub;
        sub = headerRead.stream.listen((chunk) {
          receivedHeader.addAll(chunk);
          if (receivedHeader.length >= prefixBytes && !gotHeader.isCompleted) {
            sub.pause();
            gotHeader.complete();
          }
        });
        await gotHeader.future;
        headerRead.cancel();
        await sub.cancel();
        expect(receivedHeader, payload.sublist(0, prefixBytes));
        expect(
          rangeTransport.ranges,
          isEmpty,
          reason:
              'Reopening a video with a cached header prefix must not hit origin before seeking',
        );

        // 2. Reading past the cached prefix seamlessly fetches the remaining
        //    tail of block 0 aligned to the grid boundary and delivers exact bytes.
        final fullRead = await ProgressiveRead.open(
          rangeLoader,
          source,
          rangeHeader: 'bytes=0-',
        );
        final fullBytes = await fullRead.stream.expand((c) => c).toList();
        expect(fullBytes, payload);
        expect(rangeTransport.ranges, [
          ByteRange(prefixBytes, blockSize),
          ByteRange(blockSize, totalBytes),
        ]);

        // 3. Reopening bytes=0- when block 0 is fully cached (> 64 KiB slice)
        //    must not fire a speculative upstream lookahead for block 1 before
        //    the player seeks away to a mid-video offset.
        const largeBlock = 128 * 1024;
        final largePayload = Uint8List.fromList(
          List<int>.generate(largeBlock * 2, (i) => (i * 19 + 5) & 0xff),
        );
        final largeSource = MediaSource(
          key: ResourceKey(
            tenant: 'test',
            permissionScope: 'public',
            contentId: 'cached-block0-no-lookahead',
            assetVersion: 'v1',
          ),
          uri: Uri(scheme: 'https', host: 'cdn.example', path: '/block0.mp4'),
          expectedETag: '"v1"',
        );
        final block0Cache = FileSpanCache(tempDir, maxSpanBytes: largeBlock);
        final block0Transport = MemoryTransport(bytes: largePayload);
        final block0Loader = Mp4RangeLoader(
          transport: block0Transport,
          cache: block0Cache,
          maxRangeBytes: largeBlock,
        );
        block0Loader.setActiveResource(largeSource.key);
        try {
          await block0Cache.commit(
            largeSource,
            RangeResponseInfo(
              range: ByteRange(0, largeBlock),
              totalLength: largePayload.length,
              rangeIgnored: false,
              etag: '"v1"',
              mimeType: 'video/mp4',
            ),
            Uint8List.sublistView(largePayload, 0, largeBlock),
          );
          final cachedRead = await ProgressiveRead.open(
            block0Loader,
            largeSource,
            rangeHeader: 'bytes=0-',
          );
          final firstSliceDone = Completer<void>();
          late StreamSubscription<List<int>> sliceSub;
          sliceSub = cachedRead.stream.listen((_) {
            if (!firstSliceDone.isCompleted) {
              sliceSub.pause();
              firstSliceDone.complete();
            }
          });
          await firstSliceDone.future;
          cachedRead.cancel();
          await sliceSub.cancel();
          expect(
            block0Transport.ranges,
            isEmpty,
            reason:
                'Cached block 0 must not speculatively fetch block 1 from origin before mid-video seek',
          );
        } finally {
          await block0Loader.close();
        }
      } finally {
        await rangeLoader.close();
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    },
  );

  test(
    'preempted neighbor promoted to active recovers without HTTP 502 or truncated 206 body',
    () async {
      const blockSize = 16 * 1024;
      const totalBytes = blockSize * 3;
      final item8Payload = Uint8List.fromList(
        List<int>.generate(totalBytes, (i) => (i * 23 + 9) & 0xff),
      );
      final item9Payload = Uint8List.fromList(
        List<int>.generate(blockSize, (i) => (i * 5 + 1) & 0xff),
      );
      final item8Source = MediaSource(
        key: ResourceKey(
          tenant: 'test',
          permissionScope: 'public',
          contentId: 'item8-promoted-after-preempt',
          assetVersion: 'v1',
        ),
        uri: Uri(scheme: 'https', host: 'cdn.example', path: '/item8-prom.mp4'),
      );
      final item9Source = MediaSource(
        key: ResourceKey(
          tenant: 'test',
          permissionScope: 'public',
          contentId: 'item9-active-preemptor',
          assetVersion: 'v1',
        ),
        uri: Uri(scheme: 'https', host: 'cdn.example', path: '/item9-act.mp4'),
      );

      final spanCache = _MemorySpanCache();
      spanCache.seedFull(item9Source.key, item9Payload, etag: '"item9-v1"');

      final remoteTransport = _SlowCancelRemoteTransport(
        payloadByDigest: {item8Source.key.digest: item8Payload},
        cancelSettleDelay: const Duration(milliseconds: 20),
        pauseSecondChunk: true,
      );
      final rangeLoader = Mp4RangeLoader(
        transport: remoteTransport,
        cache: spanCache,
        maxConcurrent: 1,
        maxRangeBytes: blockSize,
        prefetchYieldCooldown: const Duration(milliseconds: 200),
      );
      final proxy = Mp4LoopbackProxy(rangeLoader);
      final client = HttpClient();
      try {
        final uri8 = await proxy.register(item8Source);
        await proxy.register(item9Source);

        // Start item 8 as a paused behind neighbor while item 9 is active.
        rangeLoader.setActiveResource(item9Source.key);
        proxy.setActiveResource(item9Source.key);

        final req8 = await client.getUrl(uri8);
        req8.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
        final resp8 = await req8.close();
        expect(resp8.statusCode, 206);
        final item8Bytes = <int>[];
        final item8Done = Completer<void>();
        item8Done.future.ignore();
        final item8Sub = resp8.listen(
          item8Bytes.addAll,
          onDone: () {
            if (!item8Done.isCompleted) item8Done.complete();
          },
          onError: (Object error, StackTrace stack) {
            if (!item8Done.isCompleted) item8Done.completeError(error, stack);
          },
        );

        // Wait until item 8 is mid-stream on block 1 as a non-active neighbor.
        await remoteTransport.secondChunkPartialDelivered.future.timeout(
          const Duration(seconds: 2),
        );

        // Item 9 preempts item 8's prefetch slot, and item 8 is immediately
        // promoted to active in the same turn (simulating 10->9->8 swipe).
        final item9Lease = rangeLoader.read(
          item9Source,
          ByteRange(0, blockSize),
          priority: RangePriority.seek,
        );
        proxy.setActiveResource(item8Source.key);
        rangeLoader.setActiveResource(item8Source.key);
        remoteTransport.pauseSecondChunk = false;
        remoteTransport.releasePausedChunks();
        await item9Lease.stream.drain<void>();
        item9Lease.cancel();

        // Item 8's committed HTTP 206 response must recover at active priority
        // and deliver the full payload without truncating or failing.
        await item8Done.future.timeout(const Duration(seconds: 3));
        await item8Sub.cancel();
        expect(item8Bytes, item8Payload);
      } finally {
        client.close(force: true);
        await proxy.close();
        await rangeLoader.close();
      }
    },
  );
}

Uint8List _buildMoovAtEofMp4({
  required int totalBytes,
  required int moovOffset,
}) {
  final bytes = Uint8List(totalBytes);
  final data = ByteData.sublistView(bytes);
  // 0..23: ftyp box (24 bytes)
  data.setUint32(0, 24);
  bytes.setRange(4, 8, 'ftyp'.codeUnits);
  bytes.setRange(8, 12, 'mp42'.codeUnits);
  bytes.setRange(16, 20, 'isom'.codeUnits);
  bytes.setRange(20, 24, 'mp42'.codeUnits);
  // 24..39: 64-bit extended-size mdat header spanning 24..moovOffset
  data.setUint32(24, 1);
  bytes.setRange(28, 32, 'mdat'.codeUnits);
  data.setUint64(32, moovOffset - 24);
  // 40..63: mdat payload bytes that would decode to huge out-of-range offsets
  // if parsed as atom headers (matching douyin-qiniu-7 offsets 40/48/56).
  data.setUint32(40, 0x21114500);
  data.setUint32(48, 0xfff10a5a);
  data.setUint32(56, 0x5a5a5a5a);
  // moovOffset..totalBytes: moov box
  data.setUint32(moovOffset, totalBytes - moovOffset);
  bytes.setRange(moovOffset + 4, moovOffset + 8, 'moov'.codeUnits);
  for (var i = moovOffset + 8; i < totalBytes; i++) {
    bytes[i] = (i * 17 + 3) & 0xff;
  }
  return bytes;
}

class _StalledHeaderTransport implements RangeTransport {
  int _opens = 0;
  final _waiters = <(int target, Completer<void> completer)>[];

  Future<void> waitForOpenCount(int target) {
    if (_opens >= target) return Future<void>.value();
    final completer = Completer<void>();
    _waiters.add((target, completer));
    return completer.future.timeout(const Duration(seconds: 3));
  }

  @override
  RangeTransportOperation open(MediaSource source, ByteRange range) {
    _opens++;
    for (final waiter in _waiters.toList()) {
      if (_opens >= waiter.$1) {
        _waiters.remove(waiter);
        if (!waiter.$2.isCompleted) waiter.$2.complete();
      }
    }
    return _StalledHeaderOperation();
  }

  @override
  void close() {
    for (final waiter in _waiters.toList()) {
      if (!waiter.$2.isCompleted) {
        waiter.$2.completeError(StateError('Transport closed'));
      }
    }
    _waiters.clear();
  }
}

class _StalledHeaderOperation implements RangeTransportOperation {
  _StalledHeaderOperation() {
    _response.future.ignore();
  }

  final _response = Completer<RawRangeResponse>();
  final _settled = Completer<void>();

  @override
  Future<RawRangeResponse> get response => _response.future;

  @override
  Future<void> get settled => _settled.future;

  @override
  void cancel() {
    if (!_response.isCompleted) {
      _response.completeError(RangeRequestCancelled());
    }
    if (!_settled.isCompleted) _settled.complete();
  }
}

class _MemorySpanCache implements SpanCache {
  final _fullPayloads = <String, ({Uint8List bytes, String etag})>{};

  void seedFull(ResourceKey key, Uint8List bytes, {required String etag}) {
    _fullPayloads[key.digest] = (bytes: bytes, etag: etag);
  }

  @override
  Future<CachedRange?> read(MediaSource source, ByteRange range) async {
    final entry = _fullPayloads[source.key.digest];
    if (entry == null) return null;
    final total = entry.bytes.length;
    if (range.start >= total) return null;
    final end = range.endExclusive > total ? total : range.endExclusive;
    final actualRange = ByteRange(range.start, end);
    return CachedRange(
      info: RangeResponseInfo(
        range: actualRange,
        totalLength: total,
        rangeIgnored: false,
        etag: entry.etag,
        mimeType: 'video/mp4',
      ),
      bytes: Uint8List.sublistView(entry.bytes, range.start, end),
    );
  }

  @override
  Future<void> commit(
    MediaSource source,
    RangeResponseInfo info,
    Uint8List bytes,
  ) async {}

  @override
  Future<void> invalidate(ResourceKey key) async {
    _fullPayloads.remove(key.digest);
  }
}

class _SlowCancelRemoteTransport implements RangeTransport {
  _SlowCancelRemoteTransport({
    required this.payloadByDigest,
    required this.cancelSettleDelay,
    this.pauseSecondChunk = false,
  });

  final Map<String, Uint8List> payloadByDigest;
  final Duration cancelSettleDelay;
  bool pauseSecondChunk;
  final _openCounts = <String, int>{};
  final _pausedStreams = <void Function()>[];
  final secondChunkPartialDelivered = Completer<void>();

  int openCountFor(String digest) => _openCounts[digest] ?? 0;

  void releasePausedChunks() {
    for (final resume in _pausedStreams.toList()) {
      resume();
    }
    _pausedStreams.clear();
  }

  @override
  RangeTransportOperation open(MediaSource source, ByteRange range) {
    final digest = source.key.digest;
    _openCounts[digest] = (_openCounts[digest] ?? 0) + 1;
    final payload = payloadByDigest[digest]!;
    final total = payload.length;
    final end = range.endExclusive > total ? total : range.endExclusive;
    final slice = Uint8List.sublistView(payload, range.start, end);
    final holdMidChunk = pauseSecondChunk && range.start > 0;
    return _SlowCancelOperation(
      range: ByteRange(range.start, end),
      totalLength: total,
      bytes: slice,
      cancelSettleDelay: cancelSettleDelay,
      holdMidChunk: holdMidChunk,
      onPartialDelivered: () {
        if (!secondChunkPartialDelivered.isCompleted) {
          secondChunkPartialDelivered.complete();
        }
      },
      registerResume: _pausedStreams.add,
    );
  }

  @override
  void close() {
    releasePausedChunks();
  }
}

class _SlowCancelOperation implements RangeTransportOperation {
  _SlowCancelOperation({
    required this.range,
    required this.totalLength,
    required this.bytes,
    required this.cancelSettleDelay,
    required this.holdMidChunk,
    required this.onPartialDelivered,
    required this.registerResume,
  }) {
    _response.future.ignore();
    _body = StreamController<List<int>>(
      onListen: _startStreaming,
      onCancel: _markCancelled,
    );
    _response.complete(
      RawRangeResponse(
        statusCode: 206,
        headers: {
          'content-range':
              'bytes ${range.start}-${range.endExclusive - 1}/$totalLength',
          'content-length': '${bytes.length}',
          'etag': '"remote-v1"',
          'content-type': 'video/mp4',
        },
        body: _body.stream,
      ),
    );
  }

  final ByteRange range;
  final int totalLength;
  final Uint8List bytes;
  final Duration cancelSettleDelay;
  final bool holdMidChunk;
  final void Function() onPartialDelivered;
  final void Function(void Function()) registerResume;
  final _response = Completer<RawRangeResponse>();
  final _settled = Completer<void>();
  late final StreamController<List<int>> _body;
  bool _cancelled = false;
  bool _done = false;

  @override
  Future<RawRangeResponse> get response => _response.future;

  @override
  Future<void> get settled => _settled.future;

  void _startStreaming() {
    if (_cancelled || _done) return;
    if (!holdMidChunk || bytes.length < 4) {
      _body.add(bytes);
      _done = true;
      unawaited(_body.close());
      if (!_settled.isCompleted) _settled.complete();
      return;
    }
    final split = bytes.length ~/ 2;
    _body.add(Uint8List.sublistView(bytes, 0, split));
    onPartialDelivered();
    registerResume(() {
      if (_cancelled || _done) return;
      _body.add(Uint8List.sublistView(bytes, split));
      _done = true;
      unawaited(_body.close());
      if (!_settled.isCompleted) _settled.complete();
    });
  }

  void _markCancelled() {
    if (_cancelled || _done) return;
    _cancelled = true;
    Timer(cancelSettleDelay, () {
      if (!_settled.isCompleted) _settled.complete();
    });
  }

  @override
  void cancel() {
    if (_cancelled || _done) return;
    _cancelled = true;
    if (!_response.isCompleted) {
      _response.completeError(RangeRequestCancelled());
    }
    unawaited(_body.close());
    Timer(cancelSettleDelay, () {
      if (!_settled.isCompleted) _settled.complete();
    });
  }
}
