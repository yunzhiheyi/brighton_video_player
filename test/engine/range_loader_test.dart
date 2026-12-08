import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:flutter_test/flutter_test.dart';

MediaSource _source({
  String version = 'v1',
  String scope = 'public',
  String token = 'one',
  String? etag,
  bool immutable = true,
  DateTime? requestExpiresAt,
  DateTime? accessExpiresAt,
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
  requestExpiresAt: requestExpiresAt,
  accessExpiresAt: accessExpiresAt,
);

RawRangeResponse _response(
  ByteRange range, {
  Stream<List<int>>? body,
  String etag = '"v1"',
  int total = 100,
}) => RawRangeResponse(
  statusCode: 206,
  headers: {
    'content-range': 'bytes ${range.start}-${range.endExclusive - 1}/$total',
    'content-length': '${range.length}',
    'etag': etag,
    'content-type': 'video/mp4',
  },
  body:
      body ??
      Stream.value(List.generate(range.length, (i) => (range.start + i) % 256)),
);

Future<List<int>> _consume(RangeReadLease lease) async {
  try {
    await lease.headers;
    return await lease.stream.expand((bytes) => bytes).toList();
  } finally {
    lease.cancel();
  }
}

void main() {
  test(
    'cached seek bypasses occupied upstream slots without adding a request',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'brighton-cached-seek-',
      );
      final cache = FileSpanCache(root);
      final source = _source(etag: '"v1"');
      final transport = _Transport(null);
      final loader = Mp4RangeLoader(transport: transport, cache: cache);
      final cached = ByteRange(8, 12);
      final uncached = ByteRange(12, 16);
      try {
        await cache.commit(
          source,
          RangeResponseInfo(
            range: cached,
            totalLength: 100,
            rangeIgnored: false,
            etag: '"v1"',
            mimeType: 'video/mp4',
          ),
          Uint8List.fromList([8, 9, 10, 11]),
        );
        final first = loader.read(source, ByteRange(0, 4));
        loader.read(source, ByteRange(4, 8));
        await _until(() => transport.operations.length == 2);

        final hit = loader.read(source, cached, priority: RangePriority.seek);
        expect(await _consume(hit).timeout(const Duration(seconds: 1)), [
          8,
          9,
          10,
          11,
        ]);
        expect(transport.operations.map((operation) => operation.cancels), [
          0,
          0,
        ]);

        final miss = loader.read(
          source,
          uncached,
          priority: RangePriority.seek,
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(transport.operations, hasLength(2));
        first.cancel();
        await _until(() => transport.operations.length == 3);
        transport.operations.last.complete(_response(uncached));
        expect(await _consume(miss), [12, 13, 14, 15]);
      } finally {
        await loader.close();
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'cancelled response cleanup settles without an unhandled iterator error',
    () async {
      final received = Completer<void>();
      late StreamController<List<int>> body;
      body = StreamController<List<int>>(
        onListen: () => body.add([1, 2]),
        onCancel: () => Future<void>.error(RangeRequestCancelled()),
      );
      final transport = _Transport(
        (source, range) => _response(range, body: body.stream),
      );
      final loader = Mp4RangeLoader(transport: transport);
      final lease = loader.read(_source(), ByteRange(0, 4));
      await lease.headers;
      final subscription = lease.stream.listen((_) {
        if (!received.isCompleted) received.complete();
      }, onError: (Object _) {});
      await received.future;
      final cancelled = expectLater(
        lease.done,
        throwsA(isA<RangeRequestCancelled>()),
      );
      lease.cancel();
      await cancelled;
      await subscription.cancel();
      await lease.settled.timeout(const Duration(seconds: 1));
      await loader.close();
    },
  );
  test(
    'a seek preempts an active prefetch while preserving native teardown limits',
    () async {
      final transport = _Transport(null);
      final loader = Mp4RangeLoader(transport: transport, maxConcurrent: 1);
      final prefetch = loader.read(
        _source(),
        ByteRange(0, 4),
        priority: RangePriority.prefetch,
      );
      final cancelled = expectLater(
        _consume(prefetch),
        throwsA(isA<RangeRequestCancelled>()),
      );
      await transport.started.future;
      final seekData = _consume(
        loader.read(_source(), ByteRange(8, 12), priority: RangePriority.seek),
      );
      await cancelled;
      await _until(() => transport.operations.length == 2);
      expect(transport.operations.first.cancels, 1);
      transport.operations.last.complete(_response(ByteRange(8, 12)));
      expect(await seekData, [8, 9, 10, 11]);
      await loader.close();
    },
  );
  test('forwards the first bytes before a whole range completes', () async {
    final body = StreamController<List<int>>();
    final transport = _Transport(
      (source, range) => _response(range, body: body.stream),
    );
    final loader = Mp4RangeLoader(transport: transport);
    final lease = loader.read(_source(), ByteRange(0, 4));
    await lease.headers;
    final first = Completer<void>();
    final chunks = <int>[];
    final subscription = lease.stream.listen((bytes) {
      chunks.addAll(bytes);
      if (!first.isCompleted) first.complete();
    });
    body.add([1, 2]);
    await first.future;
    expect(chunks, [1, 2]);
    var complete = false;
    lease.done.then((_) => complete = true);
    await Future<void>.delayed(Duration.zero);
    expect(complete, isFalse);
    body.add([3, 4]);
    await body.close();
    await lease.done;
    expect(chunks, [1, 2, 3, 4]);
    await subscription.cancel();
    await loader.close();
  });

  test('shared requests replay a bounded prefix to late subscribers', () async {
    final body = StreamController<List<int>>();
    final transport = _Transport(
      (source, range) => _response(range, body: body.stream),
    );
    final loader = Mp4RangeLoader(transport: transport);
    final a = loader.read(_source(), ByteRange(0, 4));
    final first = Completer<void>();
    final aBytes = <int>[];
    final subscription = a.stream.listen((bytes) {
      aBytes.addAll(bytes);
      if (!first.isCompleted) first.complete();
    });
    await a.headers;
    body.add([0, 1]);
    await first.future;
    final b = loader.read(_source(), ByteRange(0, 4));
    final bData = _consume(b);
    body.add([2, 3]);
    await body.close();
    expect(await bData, [0, 1, 2, 3]);
    await a.done;
    expect(aBytes, [0, 1, 2, 3]);
    expect(transport.operations, hasLength(1));
    await subscription.cancel();
    await loader.close();
  });

  test(
    'cancelling one subscriber preserves the shared network request',
    () async {
      final body = StreamController<List<int>>();
      final transport = _Transport(
        (source, range) => _response(range, body: body.stream),
      );
      final loader = Mp4RangeLoader(transport: transport);
      final a = loader.read(_source(), ByteRange(0, 4));
      final b = loader.read(_source(), ByteRange(0, 4));
      final aData = _consume(a);
      final aError = expectLater(aData, throwsA(isA<RangeRequestCancelled>()));
      final bData = _consume(b);
      await b.headers;
      a.cancel();
      await aError;
      expect(transport.operations.single.cancels, 0);
      body.add([1, 2, 3, 4]);
      await body.close();
      expect(await bData, [1, 2, 3, 4]);
      expect(transport.operations, hasLength(1));
      await loader.close();
    },
  );

  test(
    'last-subscriber cancellation aborts a pending header request',
    () async {
      final transport = _Transport(null);
      final loader = Mp4RangeLoader(transport: transport);
      final lease = loader.read(_source(), ByteRange(0, 4));
      final data = _consume(lease);
      final failed = expectLater(data, throwsA(isA<RangeRequestCancelled>()));
      await transport.started.future;
      lease.cancel();
      await failed;
      expect(transport.operations.single.cancels, 1);
      await loader.close();
    },
  );

  test(
    'cancellation before scheduling starts no transport operation',
    () async {
      final transport = _Transport(null);
      final loader = Mp4RangeLoader(transport: transport);
      final lease = loader.read(_source(), ByteRange(0, 4));
      final data = _consume(lease);
      final failed = expectLater(data, throwsA(isA<RangeRequestCancelled>()));
      lease.cancel();
      await failed;
      expect(transport.operations, isEmpty);
      expect(loader.queuedReads, 0);
      await loader.close();
    },
  );

  test(
    'seek work outranks queued prefetch and concurrency is bounded',
    () async {
      final transport = _Transport(null);
      final loader = Mp4RangeLoader(transport: transport, maxConcurrent: 1);
      final first = loader.read(_source(), ByteRange(0, 4));
      final firstData = _consume(first);
      await transport.started.future;
      final prefetch = loader.read(
        _source(),
        ByteRange(4, 8),
        priority: RangePriority.prefetch,
      );
      final seek = loader.read(
        _source(),
        ByteRange(8, 12),
        priority: RangePriority.seek,
      );
      final seekData = _consume(seek);
      final prefetchData = _consume(prefetch);
      expect(loader.activeReads, 1);
      expect(loader.queuedReads, 2);
      transport.operations[0].complete(_response(ByteRange(0, 4)));
      await firstData;
      await _until(() => transport.operations.length == 2);
      expect(transport.ranges[1], ByteRange(8, 12));
      transport.operations[1].complete(_response(ByteRange(8, 12)));
      await seekData;
      await _until(() => transport.operations.length == 3);
      expect(transport.ranges[2], ByteRange(4, 8));
      transport.operations[2].complete(_response(ByteRange(4, 8)));
      await prefetchData;
      await loader.close();
    },
  );

  test('read, queue and subscription budgets reject unbounded work', () async {
    final transport = _Transport(null);
    final loader = Mp4RangeLoader(
      transport: transport,
      maxConcurrent: 1,
      maxQueued: 1,
      maxLeases: 2,
      maxRangeBytes: 8,
    );
    expect(() => loader.read(_source(), ByteRange(0, 9)), throwsArgumentError);
    final first = loader.read(_source(), ByteRange(0, 4));
    await transport.started.future;
    final second = loader.read(_source(), ByteRange(4, 8));
    expect(() => loader.read(_source(), ByteRange(8, 12)), throwsStateError);
    expect(() => loader.read(_source(), ByteRange(0, 4)), throwsStateError);
    first.cancel();
    second.cancel();
    await loader.close();
  });

  test(
    'credential and permission differences are not merged in flight',
    () async {
      final transport = _Transport((source, range) => _response(range));
      final loader = Mp4RangeLoader(transport: transport);
      final data = await Future.wait([
        _consume(loader.read(_source(token: 'a'), ByteRange(0, 4))),
        _consume(loader.read(_source(token: 'b'), ByteRange(0, 4))),
        _consume(loader.read(_source(scope: 'private'), ByteRange(0, 4))),
      ]);
      expect(data, hasLength(3));
      expect(transport.operations, hasLength(3));
      await loader.close();
    },
  );

  test('header deadline aborts the lease and native operation', () async {
    final transport = _Transport(null);
    final loader = Mp4RangeLoader(
      transport: transport,
      requestTimeout: const Duration(milliseconds: 20),
    );
    await expectLater(
      _consume(loader.read(_source(), ByteRange(0, 4))),
      throwsA(isA<TimeoutException>()),
    );
    expect(transport.operations.single.cancels, 1);
    await loader.close();
  });

  test(
    'paused consumers apply backpressure and resume without dropping bytes',
    () async {
      var generated = 0;
      Stream<List<int>> body() async* {
        for (var i = 0; i < 4; i++) {
          generated++;
          yield [i];
        }
      }

      final transport = _Transport(
        (source, range) => _response(range, body: body()),
      );
      final loader = Mp4RangeLoader(transport: transport);
      final lease = loader.read(_source(), ByteRange(0, 4));
      await lease.headers;
      final first = Completer<void>();
      final values = <int>[];
      late StreamSubscription<List<int>> subscription;
      subscription = lease.stream.listen((bytes) {
        values.addAll(bytes);
        if (!first.isCompleted) {
          subscription.pause();
          first.complete();
        }
      });
      await first.future;
      await Future<void>.delayed(Duration.zero);
      expect(generated, lessThanOrEqualTo(2));
      subscription.resume();
      await lease.done;
      expect(values, [0, 1, 2, 3]);
      await subscription.cancel();
      await loader.close();
    },
  );

  test('ignoring a zero Range streams only the bounded prefix', () async {
    final transport = _Transport(
      (source, range) => RawRangeResponse(
        statusCode: 200,
        headers: {'content-length': '100', 'etag': '"v1"'},
        body: Stream.value(List.generate(20, (i) => i)),
      ),
    );
    final loader = Mp4RangeLoader(transport: transport);
    expect(await _consume(loader.read(_source(), ByteRange(0, 4))), [
      0,
      1,
      2,
      3,
    ]);
    expect(transport.operations.single.cancels, 1);
    await loader.close();
  });

  test('ignoring a nonzero Range cannot produce shifted bytes', () async {
    final transport = _Transport(
      (source, range) => RawRangeResponse(
        statusCode: 200,
        headers: {'content-length': '100'},
        body: Stream.value([0, 1, 2, 3]),
      ),
    );
    final loader = Mp4RangeLoader(transport: transport);
    await expectLater(
      _consume(loader.read(_source(), ByteRange(10, 14))),
      throwsA(isA<RangeNotSupported>()),
    );
    await loader.close();
  });

  for (final body in [
    <int>[1, 2],
    <int>[1, 2, 3, 4, 5],
  ]) {
    test(
      'wrong body length ${body.length} never becomes a durable span',
      () async {
        final cache = _MemoryCache();
        final transport = _Transport(
          (source, range) => _response(range, body: Stream.value(body)),
        );
        final loader = Mp4RangeLoader(transport: transport, cache: cache);
        await expectLater(
          _consume(loader.read(_source(), ByteRange(0, 4))),
          throwsA(isA<RangeProtocolException>()),
        );
        expect(cache.commits, 0);
        await loader.close();
      },
    );
  }

  test(
    'representation change invalidates all old spans and blocks stitching',
    () async {
      final cache = _MemoryCache();
      final transport = _Transport(
        (source, range) =>
            _response(range, etag: range.start == 0 ? '"v1"' : '"v2"'),
      );
      final loader = Mp4RangeLoader(transport: transport, cache: cache);
      await _consume(loader.read(_source(), ByteRange(0, 4)));
      await expectLater(
        _consume(loader.read(_source(), ByteRange(4, 8))),
        throwsA(isA<RepresentationChanged>()),
      );
      expect(cache.invalidations, 1);
      expect(
        () => loader.read(_source(), ByteRange(8, 12)),
        throwsA(isA<RepresentationChanged>()),
      );
      await loader.close();
    },
  );

  test('cache I/O errors do not break validated network playback', () async {
    final cache = _MemoryCache(failReads: true, failWrites: true);
    final transport = _Transport((source, range) => _response(range));
    final loader = Mp4RangeLoader(transport: transport, cache: cache);
    final events = <RangeLoadEvent>[];
    loader.events.listen(events.add);
    expect(await _consume(loader.read(_source(), ByteRange(0, 4))), [
      0,
      1,
      2,
      3,
    ]);
    await loader.close();
    expect(
      events.map((e) => e.type),
      containsAll([
        RangeLoadEventType.cacheReadFailed,
        RangeLoadEventType.cacheWriteFailed,
      ]),
    );
  });

  test(
    'a changed representation stops other active ranges before disk invalidation',
    () async {
      final firstBody = StreamController<List<int>>();
      final cache = _MemoryCache();
      final loader = Mp4RangeLoader(
        cache: cache,
        transport: _Transport(
          (source, range) => _response(
            range,
            etag: range.start == 0 ? '"v1"' : '"v2"',
            body: range.start == 0 ? firstBody.stream : null,
          ),
        ),
      );
      final first = loader.read(_source(), ByteRange(0, 4));
      final firstData = _consume(first);
      final rejected = expectLater(
        firstData,
        throwsA(isA<RepresentationChanged>()),
      );
      await first.headers;
      await expectLater(
        _consume(loader.read(_source(), ByteRange(4, 8))),
        throwsA(isA<RepresentationChanged>()),
      );
      await rejected;
      await firstBody.close();
      expect(cache.commits, 0);
      expect(cache.invalidations, 1);
      await loader.close();
    },
  );

  test(
    'a cancelled opening operation retains its slot until it settles',
    () async {
      final transport = _Transport(null);
      final loader = Mp4RangeLoader(transport: transport, maxConcurrent: 1);
      final first = loader.read(_source(), ByteRange(0, 4));
      await transport.started.future;
      final operation = transport.operations.single;
      operation.delaySettlement = true;
      final second = loader.read(_source(), ByteRange(4, 8));
      final secondData = _consume(second);
      first.cancel();
      await Future<void>.delayed(Duration.zero);
      expect(transport.operations, hasLength(1));
      expect(loader.activeReads, 1);
      operation.settledCompleter.complete();
      await _until(() => transport.operations.length == 2);
      transport.operations[1].complete(_response(ByteRange(4, 8)));
      await secondData;
      await loader.close();
    },
  );

  test(
    'untrusted versions stream successfully without persistent publication',
    () async {
      final cache = _MemoryCache();
      final loader = Mp4RangeLoader(
        transport: _Transport((source, range) => _response(range)),
        cache: cache,
      );
      await _consume(loader.read(_source(immutable: false), ByteRange(0, 4)));
      await loader.close();
      expect(cache.commits, 0);
    },
  );

  test('expired access fails before any cache or network read', () async {
    final transport = _Transport((source, range) => _response(range));
    final loader = Mp4RangeLoader(transport: transport);
    expect(
      () => loader.read(
        _source(accessExpiresAt: DateTime.utc(2000)),
        ByteRange(0, 4),
      ),
      throwsA(isA<MediaAccessExpired>()),
    );
    expect(transport.operations, isEmpty);
    await loader.close();
  });

  test(
    'preempted unconsumed leases release activeLeases immediately without exhausting maxLeases',
    () async {
      final transport = _Transport(null);
      final loader = Mp4RangeLoader(
        transport: transport,
        maxConcurrent: 1,
        maxLeases: 2,
        prefetchYieldCooldown: Duration.zero,
      );
      final activeSource = _source(token: 'active');
      final neighborSource = MediaSource(
        key: ResourceKey(
          tenant: 'demo',
          permissionScope: 'public',
          contentId: 'neighbor',
          assetVersion: 'v1',
        ),
        uri: Uri(scheme: 'https', host: 'cdn.example', path: '/neighbor.mp4'),
      );
      loader.setActiveResource(activeSource.key);

      for (var round = 0; round < 6; round++) {
        final opsBefore = transport.operations.length;
        // Start a non-active prefetch lease and await only headers (never
        // listening to stream or calling cancel), matching ProgressiveRead.open.
        final prefetch = loader.read(
          neighborSource,
          ByteRange(0, 4),
          priority: RangePriority.prefetch,
        );
        final prefetchError = expectLater(
          prefetch.headers,
          throwsA(
            isA<RangeRequestCancelled>().having(
              (e) => e.preempted,
              'preempted',
              isTrue,
            ),
          ),
        );
        await _until(() => transport.operations.length == opsBefore + 1);

        // Preempt with an active seek read; lease budget must never leak.
        final seek = loader.read(
          activeSource,
          ByteRange(round * 4, round * 4 + 4),
          priority: RangePriority.seek,
        );
        final seekData = _consume(seek);
        await prefetchError;
        await _until(() => transport.operations.length == opsBefore + 2);
        transport.operations.last.complete(
          _response(ByteRange(round * 4, round * 4 + 4)),
        );
        await seekData;
        expect(loader.activeLeases, 0);
      }

      await loader.close();
    },
  );
}

Future<void> _until(bool Function() ready) async {
  for (var i = 0; i < 1000; i++) {
    if (ready()) return;
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  fail('Operation did not progress');
}

class _Transport implements RangeTransport {
  _Transport(this.handler);
  final RawRangeResponse Function(MediaSource, ByteRange)? handler;
  final operations = <_Operation>[];
  final ranges = <ByteRange>[];
  final started = Completer<void>();
  @override
  RangeTransportOperation open(MediaSource source, ByteRange range) {
    final operation = _Operation();
    operations.add(operation);
    ranges.add(range);
    if (!started.isCompleted) started.complete();
    if (handler != null) operation.complete(handler!(source, range));
    return operation;
  }

  @override
  void close() {
    for (final operation in operations) {
      if (!operation.responded) operation.cancel();
    }
  }
}

class _Operation implements RangeTransportOperation {
  final completer = Completer<RawRangeResponse>();
  final settledCompleter = Completer<void>();
  int cancels = 0;
  bool responded = false;
  bool delaySettlement = false;
  _Operation() {
    completer.future.ignore();
  }
  @override
  Future<RawRangeResponse> get response => completer.future;
  @override
  Future<void> get settled => settledCompleter.future;
  void complete(RawRangeResponse value) {
    responded = true;
    if (!completer.isCompleted) completer.complete(value);
    if (!delaySettlement && !settledCompleter.isCompleted) {
      settledCompleter.complete();
    }
  }

  @override
  void cancel() {
    if (cancels > 0) return;
    cancels++;
    if (!completer.isCompleted) {
      completer.completeError(RangeRequestCancelled());
    }
    if (!delaySettlement && !settledCompleter.isCompleted) {
      settledCompleter.complete();
    }
  }
}

class _MemoryCache implements SpanCache {
  _MemoryCache({this.failReads = false, this.failWrites = false});
  final bool failReads;
  final bool failWrites;
  int commits = 0;
  int invalidations = 0;
  @override
  Future<CachedRange?> read(MediaSource source, ByteRange range) async {
    if (failReads) throw const FileSystemException('Test cache read failed');
    return null;
  }

  @override
  Future<void> commit(
    MediaSource source,
    RangeResponseInfo info,
    Uint8List bytes,
  ) async {
    if (failWrites) throw const FileSystemException('Test cache write failed');
    commits++;
  }

  @override
  Future<void> invalidate(ResourceKey key) async {
    invalidations++;
  }
}
