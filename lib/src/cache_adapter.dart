import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_video_caching/flutter_video_caching.dart';
import 'package:native_dio_adapter/native_dio_adapter.dart';
import 'package:path_provider/path_provider.dart';

import 'playback_hint_store.dart';

/// Global proxy limits. Configure once, before creating any players.
class BrightonVideoCacheConfig {
  const BrightonVideoCacheConfig({
    this.maxMemoryCacheSize = 32,
    this.maxStorageCacheSize = 512,
    this.maxConcurrentDownloads = 2,
    this.segmentSize = 2,
    this.cacheDir = '',
    this.logPrint = false,
  }) : assert(maxMemoryCacheSize > 0),
       assert(maxStorageCacheSize > 0),
       assert(maxConcurrentDownloads > 0),
       assert(segmentSize > 0);

  final int maxMemoryCacheSize;
  final int maxStorageCacheSize;
  final int maxConcurrentDownloads;
  final int segmentSize;
  final String cacheDir;
  final bool logPrint;
}

/// Optional capabilities, leaving existing custom cache adapters compatible.
abstract class VideoCacheLifecycleAdapter {
  Future<bool> recoverIfNeeded();
}

abstract class VideoCacheDownloadControl {
  /// Cancels tasks for this URL, including tasks shared by other players.
  Future<void> cancelDownloads(String original);
}

/// Optional, strictly local hint. Must not perform I/O or start downloads.
/// A stale hit is allowed: the controller still falls back to the origin.
abstract class VideoCachePlaybackHint {
  bool hasFullCacheHint(String original, {Map<String, String>? headers});
}

/// Per-controller playback routes, independent of shared disk-cache ownership.
abstract class VideoCachePlaybackLease {
  Future<void> releasePlayback();
}

abstract class VideoCachePlaybackHeaders {
  /// A local gateway may keep upstream credentials server-side, so the native
  /// player need not send them to a loopback listener.
  Map<String, String> playbackHeaders(
    Uri uri,
    Map<String, String> originHeaders,
  );
}

abstract class VideoCachePlaybackPolicy {
  /// Also checked for origin fallback so proxy errors cannot bypass expiry in
  /// an explicitly authorized media descriptor.
  void validatePlaybackUri(Uri uri);
}

/// 缓存适配层：控制器只依赖这个抽象，便于后续替换缓存实现。
abstract class VideoCacheAdapter {
  Future<void> init();

  /// 返回可播放的 URL（通常是本地代理 URL）。
  Future<Uri> resolvePlayableUri(
    String original, {
    Map<String, String>? headers,
    bool? preferProxy,
  });

  /// 预缓存：提前缓存，不阻塞 UI。
  Future<void> preCache(
    String original, {
    Map<String, String>? headers,
    bool downloadNow = true,
  });

  /// 后台下载：静默下载（支持边播边下）。
  Future<void> downloadInBackground(
    String original, {
    Map<String, String>? headers,
  });

  Future<bool> isCached(
    String original, {
    Map<String, String>? headers,
    bool checkFull = false,
  });

  Future<void> removeCache(String original, {bool singleFile = false});
}

/// 基于 flutter_video_caching 的默认实现。
class FlutterVideoCacheAdapter
    implements
        VideoCacheAdapter,
        VideoCacheLifecycleAdapter,
        VideoCacheDownloadControl,
        VideoCachePlaybackHint {
  FlutterVideoCacheAdapter({this.useProxyForPlayback = true});

  static bool _globalInitialized = false;
  static Future<void>? _globalInitFuture;
  static Future<bool>? _recoveryFuture;
  static int _segmentBytes =
      const BrightonVideoCacheConfig().segmentSize * 1000 * 1000;
  final bool useProxyForPlayback;
  static final _fullCacheHints = <String, bool>{};
  static PlaybackHintStore? _hintStore;
  static BrightonVideoCacheConfig _startupConfig =
      const BrightonVideoCacheConfig();
  static int _hintRevision = 0;

  static void _persistHints() {
    final store = _hintStore;
    if (store != null) {
      unawaited(
        store.save(
          _fullCacheHints.keys.where((key) => _fullCacheHints[key] == true),
        ),
      );
    }
  }

  static final _preparingMp4 = <String, Set<_ClampedMp4Precache>>{};

  String _hintKey(String original, Map<String, String>? headers) {
    final names = headers?.keys.toList() ?? <String>[];
    names.sort();
    final canonical = jsonEncode([
      original,
      for (final name in names) [name, headers![name]],
    ]);
    return sha256.convert(utf8.encode(canonical)).toString();
  }

  @override
  bool hasFullCacheHint(String original, {Map<String, String>? headers}) =>
      _fullCacheHints[_hintKey(original, headers)] ?? false;

  Map<String, Object>? _toObjectHeaders(Map<String, String>? headers) {
    if (headers == null) return null;
    return headers.map((key, value) => MapEntry<String, Object>(key, value));
  }

  /// Restore advisory routing hints at host startup without starting a proxy.
  /// Use the same cache configuration when later initializing the proxy.
  static Future<void> restorePlaybackHints({
    BrightonVideoCacheConfig config = const BrightonVideoCacheConfig(),
  }) async {
    if (!_globalInitialized) _startupConfig = config;
    try {
      final File file;
      if (config.cacheDir.isNotEmpty) {
        final media = Directory(config.cacheDir).absolute;
        final name = sha256.convert(
          utf8.encode(media.uri.normalizePath().toString()),
        );
        file = File('${media.parent.path}/brighton-hints-$name.json');
      } else {
        final root = await getApplicationCacheDirectory();
        file = File('${root.path}/brighton-playback-hints-v1.json');
      }
      final revision = _hintRevision;
      final store = PlaybackHintStore(
        file,
        segmentBytes: config.segmentSize * 1000 * 1000,
      );
      final restored = await store.load();
      if (revision == _hintRevision) {
        for (final key in restored) {
          _fullCacheHints.putIfAbsent(key, () => true);
        }
        while (_fullCacheHints.length > 128) {
          _fullCacheHints.remove(_fullCacheHints.keys.first);
        }
      }
      _hintStore = store;
    } catch (_) {
      /* Hints must not make proxy initialization fail. */
    }
  }

  /// 全局初始化本地代理（幂等 + 并发去重）。
  static Future<void> ensureProxyInitialized({
    BrightonVideoCacheConfig config = const BrightonVideoCacheConfig(),
  }) async {
    if (_globalInitialized) return;
    final inLight = _globalInitFuture;
    if (inLight != null) {
      await inLight;
      return;
    }
    _globalInitFuture = () async {
      await VideoProxy.init(
        maxMemoryCacheSize: config.maxMemoryCacheSize,
        maxStorageCacheSize: config.maxStorageCacheSize,
        maxConcurrentDownloads: config.maxConcurrentDownloads,
        segmentSize: config.segmentSize,
        cacheDir: config.cacheDir,
        logPrint: config.logPrint,
      );
      // flutter_video_caching 1.1.x defines MB as decimal, not MiB.
      _segmentBytes = config.segmentSize * 1000 * 1000;
      await restorePlaybackHints(config: config);
      _globalInitialized = true;
    }();
    try {
      await _globalInitFuture;
    } finally {
      _globalInitFuture = null;
    }
  }

  @override
  Future<void> init() async {
    await ensureProxyInitialized(config: _startupConfig);
  }

  @override
  Future<bool> recoverIfNeeded() {
    final pending = _recoveryFuture;
    if (pending != null) return pending;
    late final Future<bool> task;
    task = _recoverProxy().whenComplete(() {
      if (identical(_recoveryFuture, task)) _recoveryFuture = null;
    });
    _recoveryFuture = task;
    return task;
  }

  Future<bool> _recoverProxy() async {
    await init();
    if (await VideoProxy.isRunning()) return false;
    await VideoProxy.restart();
    return true;
  }

  @override
  Future<void> cancelDownloads(String original) async {
    for (final preparation in _preparingMp4[original] ?? const {}) {
      preparation.cancel();
    }
    if (!_globalInitialized) return;
    final manager = VideoProxy.downloadManager;
    final releasedSlot = manager.downloadingTasks.any(
      (task) => task.url == original,
    );
    // The SDK otherwise waits for body progress before cancelling a paused
    // request. A request stalled at response headers may never report progress.
    for (final task in manager.allTasks.toList()) {
      if (task.url == original) {
        task.cancelToken?.cancel('Explicit cache download cancellation');
      }
    }
    manager.cancelTaskAboutUrl(original);
    // Unlike successful completion, the SDK's explicit cancel path does not
    // wake queued work. Only pump after cancelling an occupied download slot.
    if (releasedSlot && manager.allTasks.isNotEmpty) {
      await manager.roundTask();
    }
  }

  @override
  Future<Uri> resolvePlayableUri(
    String original, {
    Map<String, String>? headers,
    bool? preferProxy,
  }) async {
    final useProxy = preferProxy ?? useProxyForPlayback;
    if (!useProxy) {
      return Uri.parse(original);
    }
    await init();
    return original.toLocalUri();
  }

  @override
  Future<void> preCache(
    String original, {
    Map<String, String>? headers,
    bool downloadNow = true,
  }) async {
    await _precache(original, headers, segments: 2, downloadNow: downloadNow);
  }

  @override
  Future<void> downloadInBackground(
    String original, {
    Map<String, String>? headers,
  }) async {
    await _precache(
      original,
      headers,
      segments: 9999,
      downloadNow: true,
      priority: 0,
    );
  }

  Future<void> _precache(
    String original,
    Map<String, String>? headers, {
    required int segments,
    required bool downloadNow,
    int priority = 1,
  }) async {
    final preparation = _ClampedMp4Precache();
    final pending = _preparingMp4.putIfAbsent(original, () => {});
    pending.add(preparation);
    try {
      await init();
      if (preparation.isCancelled) return;
      if (VideoProxy.urlMatcherImpl.matchMp4(original.toSafeUri())) {
        await preparation.precache(
          original,
          _toObjectHeaders(headers),
          segments,
          downloadNow,
          false,
          priority,
        );
      } else {
        await VideoCaching.precache(
          original,
          headers: _toObjectHeaders(headers),
          cacheSegments: segments,
          downloadNow: downloadNow,
          priority: priority,
        );
      }
    } on _PrecacheCancelled {
      // Explicit cancellation finishes preparation without publishing an error.
    } finally {
      pending.remove(preparation);
      if (pending.isEmpty) _preparingMp4.remove(original);
    }
  }

  @override
  Future<bool> isCached(
    String original, {
    Map<String, String>? headers,
    bool checkFull = false,
  }) async {
    final revision = _hintRevision;
    await init();
    final uri = original.toSafeUri();
    final cached = VideoProxy.urlMatcherImpl.matchMp4(uri)
        ? await _hasLocalMp4(uri, _toObjectHeaders(headers), checkFull)
        : await VideoCaching.isCached(
            original,
            headers: _toObjectHeaders(headers),
            cacheSegments: checkFull ? 9999 : 2,
          );
    if (checkFull && revision == _hintRevision) {
      final key = _hintKey(original, headers);
      final previous = _fullCacheHints.remove(key) ?? false;
      if (cached) {
        _fullCacheHints[key] = true;
        if (_fullCacheHints.length > 128) {
          _fullCacheHints.remove(_fullCacheHints.keys.first);
        }
      }
      if (previous != cached) _persistHints();
    }
    return cached;
  }

  // A status read must not perform a remote HEAD or start a download. Use the
  // SDK's own metadata/range keys and completed-file index, without reading each
  // large segment into Dart memory. This is presence, not remote revalidation.
  Future<bool> _hasLocalMp4(
    Uri uri,
    Map<String, Object>? headers,
    bool full,
  ) async {
    final cache = LruCacheSingleton();
    await cache.storageSizeInBytes(); // Initialize the SDK's local index once.
    DownloadTask task(int start, int end) => DownloadTask(
      uri: uri,
      headers: headers,
      startRange: start,
      endRange: end,
    );
    final metadataKey = task(0, 1).matchUrl;
    final metadata =
        await cache.memoryGet(metadataKey) ??
        await cache.storageGet(metadataKey);
    if (metadata == null || metadata.length > 32) return false;
    int? length;
    try {
      length = int.tryParse(utf8.decode(metadata));
    } on FormatException {
      return false;
    }
    if (length == null || length <= 0) return false;
    final total = (length + _segmentBytes - 1) ~/ _segmentBytes;
    if (full && total > 9999) return false;
    final count = full || total < 2 ? total : 2;
    Future<bool> hasRange(int start, int end, int expected) async {
      final key = task(start, end).matchUrl;
      final memory = await cache.memoryGet(key);
      if (memory != null) return memory.length == expected;
      final file = cache.storageMap()[key];
      if (file is! File || file.path.endsWith('.tmp')) return false;
      try {
        return await file.length() == expected;
      } on FileSystemException catch (error) {
        if (error.osError?.errorCode == 2) {
          return false; // Evicted concurrently.
        }
        rethrow;
      }
    }

    Future<bool> hasSegment(int i) async {
      final start = i * _segmentBytes;
      final unboundedEnd = start + _segmentBytes - 1;
      final end = unboundedEnd < length! ? unboundedEnd : length - 1;
      if (await hasRange(start, end, end - start + 1)) return true;
      // Older precache calls stored EOF bytes under an overlong range key.
      // They prove partial data only: the playback parser uses the clamped key.
      return !full &&
          end != unboundedEnd &&
          await hasRange(start, unboundedEnd, end - start + 1);
    }

    const batchSize = 8;
    for (var base = 0; base < count; base += batchSize) {
      final limit = base + batchSize < count ? base + batchSize : count;
      final results = await Future.wait([
        for (var i = base; i < limit; i++) hasSegment(i),
      ]);
      if (results.any((present) => !present)) return false;
    }
    return true;
  }

  @override
  Future<void> removeCache(String original, {bool singleFile = false}) async {
    ++_hintRevision;
    _fullCacheHints.clear();
    _persistHints();
    await init();
    _fullCacheHints.clear();
    _persistHints();
    await LruCacheSingleton().removeCacheByUrl(
      original,
      singleFile: singleFile,
    );
  }
}

// Preserve the SDK's queue, concurrency, priority and completion behavior while
// making precache keys identical to those used by its MP4 playback parser.
class _ClampedMp4Precache extends UrlParserMp4 {
  int? _length;
  final _cancelled = Completer<void>();
  final _headCancel = CancelToken();
  bool get isCancelled => _cancelled.isCompleted;

  void cancel() {
    if (!isCancelled) {
      _cancelled.complete();
      _headCancel.cancel('Explicit MP4 preparation cancellation');
    }
  }

  void _checkCancellation() {
    if (isCancelled) throw const _PrecacheCancelled();
  }

  @override
  Future<int> head(Uri uri, {Map<String, Object>? headers}) async {
    _checkCancellation();
    // Return promptly even if the transport is still closing its connection.
    final length = await Future.any<int>([
      _headLength(uri, headers),
      _cancelled.future.then<int>((_) => throw const _PrecacheCancelled()),
    ]);
    _checkCancellation();
    _length = length > 0 ? length : null;
    return length;
  }

  Future<int> _headLength(Uri uri, Map<String, Object>? headers) async {
    final builder = VideoProxy.httpClientBuilderImpl;
    final client = builder.create();
    try {
      if (headers != null) {
        final local = uri.toString().toLocalUri();
        final proxyHost = '${local.host}:${local.port}';
        for (final entry in headers.entries) {
          final name = entry.key.toLowerCase();
          if (name == 'range' || name == 'host' && entry.value == proxyHost) {
            continue;
          }
          client.options.headers[entry.key] = entry.value;
        }
      }
      final useNative =
          (Platform.isIOS || Platform.isAndroid) &&
          uri.scheme == 'https' &&
          uri.userInfo.isEmpty &&
          builder.runtimeType == HttpClientDefault &&
          HttpOverrides.current == null &&
          HttpClient.findProxyFromEnvironment(uri) == 'DIRECT';
      final responseHeaders =
          (useNative ? await _nativeHead(client, uri) : null) ??
          (await client.headUri<Object?>(
            uri,
            cancelToken: _headCancel,
          )).headers;
      final contentRange = responseHeaders.value(
        HttpHeaders.contentRangeHeader,
      );
      if (contentRange != null) {
        final total = RegExp(
          r'bytes (\d+)-(\d+)/(\d+)',
        ).firstMatch(contentRange)?.group(3);
        if (total != null && total.isNotEmpty && total != '0') {
          return int.parse(total);
        }
      }
      return int.tryParse(
            responseHeaders.value(HttpHeaders.contentLengthHeader) ?? '-1',
          ) ??
          -1;
    } catch (_) {
      _checkCancellation();
      rethrow;
    } finally {
      // Also release on cancellation, request errors and Content-Range returns.
      client.close();
    }
  }

  Future<Headers?> _nativeHead(Dio client, Uri uri) async {
    final adapter = NativeAdapter(
      createCupertinoConfiguration: () =>
          URLSessionConfiguration.ephemeralSessionConfiguration()
            ..cache = null
            ..httpShouldSetCookies = false,
      createFallbackAdapter: (_, _) => IOHttpClientAdapter(),
    );
    final request = Options(
      method: 'HEAD',
      followRedirects: false,
    ).compose(client.options, uri.toString());
    try {
      // Await the native abort before closing. Dio's cancellation race can
      // finish before URLSession has released its task.
      final response = await adapter.fetch(request, null, _cancelled.future);
      await response.stream.drain<void>();
      _checkCancellation();
      // Let the SDK apply its existing policy for redirected URLs and headers.
      if (response.isRedirect) return null;
      final headers = Headers.fromMap(response.headers);
      if (!request.validateStatus(response.statusCode)) {
        throw DioException.badResponse(
          statusCode: response.statusCode,
          requestOptions: request,
          response: Response<void>(
            requestOptions: request,
            statusCode: response.statusCode,
            headers: headers,
          ),
        );
      }
      return headers;
    } finally {
      adapter.close();
    }
  }

  void _clamp(DownloadTask task) {
    final length = _length, end = task.endRange;
    if (length != null && end != null && end >= length) {
      task.endRange = length - 1;
    }
  }

  @override
  Future<Uint8List?> cache(DownloadTask task) async {
    _checkCancellation();
    _clamp(task);
    final data = await super.cache(task);
    _checkCancellation();
    return data;
  }

  @override
  Future<void> push(DownloadTask task) {
    if (isCancelled) return Future<void>.value();
    _clamp(task);
    return super.push(task);
  }
}

class _PrecacheCancelled implements Exception {
  const _PrecacheCancelled();
}
