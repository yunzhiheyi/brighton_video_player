import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_video_caching/flutter_video_caching.dart';
// SDK fixture setup only; production uses the SDK's exported cache APIs.
import 'package:flutter_video_caching/ext/file_ext.dart';
import 'package:flutter_video_caching/global/config.dart';

const _segment = 2 * 1000 * 1000;

void main() {
  late Directory root;
  late _HeadBuilder network;
  var sequence = 0;
  late String url;
  final adapter = _ReadyAdapter();
  final cache = LruCacheSingleton();
  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('brighton-cache-status-');
    FileExt.cacheRootPath = root.path;
    expect(Config.segmentSize, _segment);
    expect(Config.segmentSize, 2 * Config.mbSize);
    Config.logPrint = false;
  });
  setUp(() async {
    await cache.memoryClear();
    await cache.storageClear();
    VideoProxy.urlMatcherImpl = UrlMatcherDefault();
    network = _HeadBuilder();
    VideoProxy.httpClientBuilderImpl = network;
    url = 'http://cache.test/video-${++sequence}.mp4';
  });
  tearDownAll(() async {
    await cache.memoryClear();
    await cache.storageClear();
    if (root.existsSync()) await root.delete(recursive: true);
  });
  DownloadTask task(int start, int end) =>
      DownloadTask(uri: Uri.parse(url), startRange: start, endRange: end);
  Future<void> put(
    DownloadTask task,
    int size, {
    List<int>? bytes,
    bool temporary = false,
  }) async {
    final dir = Directory('${root.path}/${url.generateMd5}');
    await dir.create(recursive: true);
    final file = File(
      '${dir.path}/${task.saveFileName}${temporary ? '.tmp' : ''}',
    );
    if (bytes != null) {
      await file.writeAsBytes(bytes);
    } else {
      final handle = await file.open(mode: FileMode.write);
      await handle.truncate(size);
      await handle.close();
    }
    await cache.storagePut(task.matchUrl, file);
  }

  Future<void> metadata(int length) =>
      put(task(0, 1), 0, bytes: utf8.encode('$length'));

  test('empty MP4 cache lookup does not contact an offline origin', () async {
    expect(await adapter.isCached(url, checkFull: true), false);
    expect(await adapter.isCached(url), false);
    expect(network.attempts, 0);
  });
  test(
    'complete local ranges are found offline and publish a full hint',
    () async {
      await metadata(_segment + 17);
      await put(task(0, _segment - 1), _segment);
      await put(task(_segment, _segment + 16), 17);
      expect(await adapter.isCached(url, checkFull: true), true);
      expect(adapter.hasFullCacheHint(url), true);
      expect(network.attempts, 0);
    },
  );
  test(
    'two prefix ranges remain partial when later ranges are missing',
    () async {
      await metadata(3 * _segment + 17);
      await put(task(0, _segment - 1), _segment);
      await put(task(_segment, 2 * _segment - 1), _segment);
      expect(await adapter.isCached(url), true);
      expect(await adapter.isCached(url, checkFull: true), false);
    },
  );
  test('truncated tail cannot become a complete cache hit', () async {
    await metadata(_segment + 17);
    await put(task(0, _segment - 1), _segment);
    await put(task(_segment, _segment + 16), 16);
    expect(await adapter.isCached(url, checkFull: true), false);
  });
  test('temporary segment cannot become a complete cache hit', () async {
    await metadata(17);
    await put(task(0, 16), 17, temporary: true);
    expect(await adapter.isCached(url, checkFull: true), false);
  });
  test(
    'legacy overlong tail is partial data, not a playable full-cache hint',
    () async {
      await metadata(_segment + 17);
      await put(task(0, _segment - 1), _segment);
      await put(task(_segment, 2 * _segment - 1), 17);
      expect(await adapter.isCached(url), true);
      expect(await adapter.isCached(url, checkFull: true), false);
      expect(adapter.hasFullCacheHint(url), false);
    },
  );
  test(
    'corrupt local length metadata is a miss, without a network probe',
    () async {
      await put(task(0, 1), 0, bytes: [0xff, 0]);
      expect(await adapter.isCached(url, checkFull: true), false);
      expect(network.attempts, 0);
    },
  );
  test('MP4 precache queues the exact EOF-clamped tail', () async {
    network.allow = true;
    network.length = _segment + 17;
    final manager = DownloadManager(1);
    VideoProxy.downloadManager = manager;
    try {
      await adapter.preCache(url, downloadNow: false);
      final wait = Stopwatch()..start();
      while (manager.allTasks.length < 2 && wait.elapsedMilliseconds < 2000) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(
        manager.allTasks.map((t) => [t.startRange, t.endRange]),
        unorderedEquals([
          [0, _segment - 1],
          [_segment, _segment + 16],
        ]),
      );
      expect(network.attempts, 1);
    } finally {
      manager.dispose();
    }
  });
  for (final background in [false, true]) {
    test(
      'cancel pending HEAD aborts its client: background=$background',
      () async {
        network.allow = true;
        network.length = 17;
        network.gate = Completer<void>();
        final pending = background
            ? adapter.downloadInBackground(url)
            : adapter.preCache(url, downloadNow: false);
        try {
          await network.entered.future;
          await _ReadyAdapter().cancelDownloads(url);
          await pending.timeout(const Duration(seconds: 1));
          await Future<void>.delayed(Duration.zero);
          expect(network.cancelled, 1);
          expect(network.closed, 1);
        } finally {
          network.gate!.complete();
          await pending;
          await Future<void>.delayed(Duration.zero);
        }
      },
    );
  }
  for (final contentRange in [null, 'bytes 0-0/17']) {
    test('successful HEAD releases its client: range=$contentRange', () async {
      network.allow = true;
      network.length = 17;
      network.contentRange = contentRange;
      final manager = _RecordingDownloadManager();
      VideoProxy.downloadManager = manager;
      try {
        await adapter.preCache(
          url,
          headers: {
            'Range': 'bytes=0-0',
            'Host': Config.serverUrl,
            'Authorization': 'Bearer fixture',
          },
          downloadNow: false,
        );
        expect(network.closed, 1);
        expect(network.cancelled, 0);
        final request = network.requests.single;
        expect(
          request.headers.keys.map((k) => k.toLowerCase()),
          isNot(contains('range')),
        );
        expect(
          request.headers.keys.map((k) => k.toLowerCase()),
          isNot(contains('host')),
        );
        expect(request.headers['Authorization'], 'Bearer fixture');
        expect(request.headers['X-Builder'], 'retained');
        expect(request.connectTimeout, const Duration(seconds: 7));
      } finally {
        manager.dispose();
      }
    });
  }
  test('real HEAD errors propagate and release the client', () async {
    network.allow = true;
    network.failure = StateError('genuine HEAD failure');
    await expectLater(
      adapter.preCache(url),
      throwsA(
        isA<DioException>().having(
          (error) => error.error.toString(),
          'original error',
          contains('genuine HEAD failure'),
        ),
      ),
    );
    expect(network.closed, 1);
    expect(network.cancelled, 0);
  });
  test('legacy SDK control queues an overlong EOF tail', () async {
    network.allow = true;
    network.length = _segment + 17;
    final manager = DownloadManager(1);
    VideoProxy.downloadManager = manager;
    try {
      await VideoCaching.precache(url, downloadNow: false);
      final wait = Stopwatch()..start();
      while (manager.allTasks.length < 2 && wait.elapsedMilliseconds < 2000) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(manager.allTasks.length, 2);
      expect(manager.allTasks.last.endRange, 2 * _segment - 1);
      expect(manager.allTasks.last.endRange, greaterThan(network.length - 1));
    } finally {
      manager.dispose();
    }
  });
  for (final background in [false, true]) {
    test(
      'cancel during MP4 HEAD prevents late ${background ? 'background download' : 'precache'} jobs',
      () async {
        network.allow = true;
        network.length = _segment + 17;
        network.gate = Completer<void>();
        final manager = _RecordingDownloadManager();
        VideoProxy.downloadManager = manager;
        final pending = background
            ? adapter.downloadInBackground(url)
            : adapter.preCache(url, downloadNow: false);
        try {
          await network.entered.future.timeout(const Duration(seconds: 2));
          // Cache tasks are global; cancellation from another adapter must work.
          await _ReadyAdapter().cancelDownloads(url);
          // Cancellation completes preparation before the held HEAD returns.
          await pending.timeout(const Duration(seconds: 1));
          network.gate!.complete();
          await pending;
          await Future<void>.delayed(const Duration(milliseconds: 100));
          expect(manager.allTasks, isEmpty);
          expect(manager.executed, isEmpty);
          expect(await adapter.isCached(url), false);
          // Explicit cancellation must not permanently disable the same URL.
          await adapter.preCache(url, downloadNow: false);
          final wait = Stopwatch()..start();
          while (manager.allTasks.length < 2 &&
              wait.elapsedMilliseconds < 2000) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(
            manager.allTasks.map((t) => [t.startRange, t.endRange]),
            unorderedEquals([
              [0, _segment - 1],
              [_segment, _segment + 16],
            ]),
          );
        } finally {
          if (!network.gate!.isCompleted) network.gate!.complete();
          await pending;
          manager.dispose();
        }
      },
    );
  }
  test(
    'cancel before cache initialization finishes skips HEAD and queueing',
    () async {
      network.allow = true;
      network.length = _segment + 17;
      final gate = Completer<void>();
      final pending = _InitializingAdapter(
        gate.future,
      ).preCache(url, downloadNow: false);
      await _ReadyAdapter().cancelDownloads(url);
      gate.complete();
      await pending;
      expect(network.attempts, 0);
    },
  );
  test(
    'cancelled HEAD late errors are consumed; ordinary errors still propagate',
    () async {
      network.allow = true;
      network.length = 17;
      network.gate = Completer<void>();
      network.failure = StateError('late HEAD failure');
      final pending = adapter.preCache(url, downloadNow: false);
      await network.entered.future;
      await _ReadyAdapter().cancelDownloads(url);
      await pending.timeout(const Duration(seconds: 1));
      network.gate!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      network.allow = false;
      await expectLater(adapter.preCache(url), throwsA(isA<StateError>()));
    },
  );
  test('cancelling one URL leaves a different pending URL usable', () async {
    network.allow = true;
    network.length = _segment + 17;
    network.gate = Completer<void>();
    final manager = _RecordingDownloadManager();
    VideoProxy.downloadManager = manager;
    final otherUrl = '$url?other=1';
    final cancelled = adapter.preCache(url, downloadNow: false);
    final other = adapter.preCache(otherUrl, downloadNow: false);
    try {
      final watch = Stopwatch()..start();
      while (network.attempts < 2 && watch.elapsedMilliseconds < 2000) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(network.attempts, 2);
      await _ReadyAdapter().cancelDownloads(url);
      await cancelled.timeout(const Duration(seconds: 1));
      network.gate!.complete();
      await other;
      while (manager.allTasks.length < 2 && watch.elapsedMilliseconds < 2000) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(manager.allTasks.length, 2);
      expect(manager.allTasks.every((task) => task.url == otherUrl), true);
    } finally {
      if (!network.gate!.isCompleted) network.gate!.complete();
      await Future.wait([cancelled, other]);
      manager.dispose();
    }
  });
  test('real local I/O failure remains an error', () async {
    await metadata(17);
    await cache.memoryPut(
      task(0, 1).matchUrl,
      Uint8List.fromList(utf8.encode('17')),
    );
    final key = task(0, 16).matchUrl;
    cache.storageMap()[key] = _BrokenFile();
    try {
      await expectLater(
        adapter.isCached(url, checkFull: true),
        throwsA(isA<FileSystemException>()),
      );
    } finally {
      cache.storageMap().remove(key);
    }
  });
  test(
    'multi-segment local MP4 check batches checks and matches header-scoped hints',
    () async {
      const segments = 10;
      const total = segments * _segment + 5;
      await metadata(total);
      for (var i = 0; i < segments; i++) {
        await put(task(i * _segment, (i + 1) * _segment - 1), _segment);
      }
      await put(task(segments * _segment, total - 1), 5);
      const headers = {'Authorization': 'Bearer secret-token'};
      expect(
        await adapter.isCached(url, headers: headers, checkFull: true),
        true,
      );
      expect(adapter.hasFullCacheHint(url, headers: headers), true);
      expect(adapter.hasFullCacheHint(url), false);

      // Removing one segment in the second batch (>= 8) must invalidate full check.
      final tailKey = task(9 * _segment, 10 * _segment - 1).matchUrl;
      cache.storageMap().remove(tailKey);
      expect(
        await adapter.isCached(url, headers: headers, checkFull: true),
        false,
      );
      expect(adapter.hasFullCacheHint(url, headers: headers), false);
    },
  );
}

class _ReadyAdapter extends FlutterVideoCacheAdapter {
  @override
  Future<void> init() async {}
}

class _InitializingAdapter extends FlutterVideoCacheAdapter {
  _InitializingAdapter(this.ready);
  final Future<void> ready;
  @override
  Future<void> init() => ready;
}

class _HeadBuilder extends HttpClientBuilder {
  int attempts = 0, length = 0;
  int cancelled = 0, closed = 0;
  String? contentRange;
  final requests = <RequestOptions>[];
  bool allow = false;
  Completer<void>? gate;
  Object? failure;
  final entered = Completer<void>();
  @override
  Dio create() {
    attempts++;
    if (!allow) {
      throw StateError('Cache lookup unexpectedly contacted the origin');
    }
    return Dio(
      BaseOptions(
        headers: {'X-Builder': 'retained'},
        connectTimeout: const Duration(seconds: 7),
      ),
    )..httpClientAdapter = _HeadAdapter(this);
  }
}

class _HeadAdapter implements HttpClientAdapter {
  _HeadAdapter(this.owner);
  final _HeadBuilder owner;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<dynamic>? cancelFuture,
  ) async {
    expect(options.method, 'HEAD');
    owner.requests.add(options);
    cancelFuture?.then((_) => owner.cancelled++);
    if (!owner.entered.isCompleted) owner.entered.complete();
    await owner.gate?.future;
    if (owner.failure != null) throw owner.failure!;
    return ResponseBody.fromString(
      '',
      200,
      headers: {
        'content-length': ['${owner.length}'],
        if (owner.contentRange != null) 'content-range': [owner.contentRange!],
      },
    );
  }

  @override
  void close({bool force = false}) {
    owner.closed++;
  }
}

class _RecordingDownloadManager extends DownloadManager {
  final executed = <DownloadTask>[];
  @override
  Future<DownloadTask> executeTask(DownloadTask task) async {
    executed.add(task);
    return addTask(task);
  }
}

class _BrokenFile implements File {
  @override
  String get path => '/cache/io-failure.mp4';
  @override
  Future<int> length() async => throw FileSystemException(
    'read failed',
    path,
    const OSError('I/O failure', 5),
  );
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
