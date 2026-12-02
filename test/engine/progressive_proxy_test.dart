import 'dart:async';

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
}
