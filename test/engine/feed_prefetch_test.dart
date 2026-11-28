import 'dart:async';
import 'dart:io';

import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter_test/flutter_test.dart';

import 'memory_transport.dart';

void main() {
  late Directory root;
  late MemoryTransport transport;
  late Mp4RangeLoader loader;
  late FeedPrefetchCoordinator coordinator;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('brighton-prefetch-');
    transport = MemoryTransport();
    loader = Mp4RangeLoader(
      transport: transport,
      cache: FileSpanCache(root),
      maxRangeBytes: 4,
    );
    coordinator = FeedPrefetchCoordinator(loader);
  });
  tearDown(() async {
    await coordinator.close();
    await loader.close();
    await root.delete(recursive: true);
  });
  test(
    'a second coordinator is not charged for foreign shared-loader requests',
    () async {
      final other = FeedPrefetchCoordinator(
        loader,
        scene: PlaybackScene.single,
      );
      try {
        coordinator.activate(memorySource(), next: memorySource(id: 'b'));
        await coordinator.settled;
        await Future<void>.delayed(Duration.zero);
        expect(coordinator.stats.downloadedBytes, 4);
        expect(other.stats.downloadedBytes, 0);
      } finally {
        await other.close();
      }
    },
  );
  test(
    'cache consumption counts offset intersections once, including seeks inside the prefetched window',
    () async {
      final next = memorySource(id: 'b');
      coordinator.activate(memorySource(), next: next);
      await coordinator.settled;
      coordinator.activate(next);
      for (final range in [ByteRange(2, 4), ByteRange(1, 3), ByteRange(0, 4)]) {
        final lease = loader.read(next, range);
        await lease.stream.drain<void>();
        lease.cancel();
      }
      await Future<void>.delayed(Duration.zero);
      expect(coordinator.stats.consumedCacheBytes, 4);
      expect(transport.ranges, hasLength(1));
    },
  );
  test(
    'coalesced prefetch operations are charged only to the initiating coordinator',
    () async {
      final other = FeedPrefetchCoordinator(loader);
      try {
        coordinator.activate(memorySource(), next: memorySource(id: 'b'));
        other.activate(memorySource(), next: memorySource(id: 'b'));
        await Future.wait([coordinator.settled, other.settled]);
        expect(transport.ranges, hasLength(1));
        expect(coordinator.stats.completed, 1);
        expect(other.stats.completed, 1);
        expect(coordinator.stats.downloadedBytes, 4);
        expect(other.stats.downloadedBytes, 0);
      } finally {
        await other.close();
      }
    },
  );

  test('single playback allocates no adjacent preload slot', () async {
    await coordinator.close();
    coordinator = FeedPrefetchCoordinator(loader, scene: PlaybackScene.single);
    coordinator.activate(memorySource(), next: memorySource(id: 'b'));
    await coordinator.settled;
    expect(transport.ranges, isEmpty);
  });
  test(
    'only one next window is prefetched and actually consumed by a native-style read',
    () async {
      final next = memorySource(id: 'b');
      coordinator.activate(memorySource(), next: next);
      await coordinator.settled;
      expect(transport.sources.single.key, next.key);
      expect(coordinator.stats.completed, 1);
      coordinator.activate(next);
      final read = await ProgressiveRead.open(
        loader,
        next,
        rangeHeader: 'bytes=0-3',
      );
      expect(await read.stream.expand((e) => e).toList(), [0, 1, 2, 3]);
      await Future<void>.delayed(Duration.zero);
      expect(transport.ranges, hasLength(1));
      expect(coordinator.stats.downloadedBytes, 4);
      expect(coordinator.stats.consumedCacheBytes, 4);
    },
  );
  test(
    'rapid jumps and direction reversal cancel obsolete prefetch before transport starts',
    () async {
      coordinator.activate(memorySource(), next: memorySource(id: 'b'));
      coordinator.activate(
        memorySource(id: 'b'),
        next: memorySource(id: 'c'),
      );
      coordinator.activate(memorySource(id: 'b'), next: memorySource());
      await coordinator.settled;
      expect(transport.sources.single.key, memorySource().key);
      expect(coordinator.stats.activations, 3);
      expect(coordinator.stats.cancelled, 2);
      expect(coordinator.stats.failed, 0);
    },
  );
  test(
    'unverified or already-current sources never spend preload bytes',
    () async {
      coordinator.activate(
        memorySource(),
        next: memorySource(id: 'b', immutable: false),
      );
      coordinator.activate(memorySource(), next: memorySource());
      await coordinator.settled;
      expect(transport.ranges, isEmpty);
    },
  );
  test(
    'cancelled partial downloads are included in observed byte cost',
    () async {
      await coordinator.close();
      await loader.close();
      final listened = Completer<void>();
      final body = StreamController<List<int>>(onListen: listened.complete);
      transport = MemoryTransport(
        handler: (range) => RawRangeResponse(
          statusCode: 206,
          headers: {'content-range': 'bytes 0-3/20', 'content-length': '4'},
          body: body.stream,
        ),
      );
      loader = Mp4RangeLoader(
        transport: transport,
        cache: FileSpanCache(root),
        maxRangeBytes: 4,
      );
      coordinator = FeedPrefetchCoordinator(loader);
      coordinator.activate(memorySource(), next: memorySource(id: 'b'));
      await listened.future;
      final observed = loader.events.firstWhere(
        (event) => event.type == RangeLoadEventType.upstreamBytes,
      );
      body.add([0, 1]);
      await observed;
      coordinator.cancel();
      await coordinator.settled;
      await body.close();
      expect(coordinator.stats.cancelled, 1);
      expect(coordinator.stats.downloadedBytes, 2);
      expect(coordinator.stats.completed, 0);
      expect(coordinator.stats.failed, 0);
    },
  );
  test('cache write failure cannot be counted as a ready preload', () async {
    await coordinator.close();
    await loader.close();
    loader = Mp4RangeLoader(
      transport: MemoryTransport(),
      cache: FileSpanCache(root, maxStorageBytes: 2),
      maxRangeBytes: 4,
    );
    coordinator = FeedPrefetchCoordinator(loader);
    coordinator.activate(memorySource(), next: memorySource(id: 'b'));
    await coordinator.settled;
    expect(coordinator.stats.completed, 0);
    expect(coordinator.stats.failed, 1);
  });
  test(
    'closed coordinator refuses new activations without touching a shared loader',
    () async {
      await coordinator.close();
      expect(() => coordinator.activate(memorySource()), throwsStateError);
      final lease = loader.read(memorySource(), ByteRange(0, 4));
      await lease.stream.drain<void>();
      expect(transport.closed, isFalse);
    },
  );
}
