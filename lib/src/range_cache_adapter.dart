import 'dart:async';
import 'dart:math';

import 'cache_adapter.dart';
import 'engine/progressive_proxy.dart';
import 'engine/range_loader.dart';
import 'engine/resource.dart';
import 'engine/span_cache.dart';

/// Opt-in adapter. One instance per controller, sharing a loader/proxy/cache.
/// It requires an explicitly authorized, versioned MediaSource and never infers
/// content identity or permission by deleting URL query parameters.
class RangeVideoCacheAdapter
    implements
        VideoCacheAdapter,
        VideoCachePlaybackLease,
        VideoCacheDownloadControl,
        VideoCachePlaybackHint,
        VideoCacheLifecycleAdapter,
        VideoCachePlaybackHeaders,
        VideoCachePlaybackPolicy,
        VideoCacheProxyHealth,
        VideoCachePriorityAdapter {
  RangeVideoCacheAdapter({
    required this.source,
    required this.loader,
    required this.proxy,
    int? preloadBytes,
    this.maxFullDownloadBytes = 512 * 1024 * 1024,
  }) : preloadBytes = preloadBytes ?? loader.maxRangeBytes {
    if (this.preloadBytes != loader.maxRangeBytes ||
        maxFullDownloadBytes <= 0) {
      throw ArgumentError('Invalid preload or download budget');
    }
  }
  final MediaSource source;
  final Mp4RangeLoader loader;
  final Mp4LoopbackProxy proxy;
  final int preloadBytes;
  final int maxFullDownloadBytes;
  final _downloads = <RangeReadLease>{};
  Future<Uri>? _route;
  Future<void>? _download;
  int _revision = 0;
  bool _released = false;
  bool _full = false;

  void _check(String original, Map<String, String>? headers) {
    if (_released) throw StateError('Playback adapter released');
    source.checkAccess(loader.now());
    final normalized = {
      for (final entry in (headers ?? <String, String>{}).entries)
        entry.key.toLowerCase(): entry.value,
    };
    if (Uri.parse(original) != source.uri ||
        normalized.length != source.headers.length ||
        normalized.entries.any((e) => source.headers[e.key] != e.value)) {
      throw ArgumentError(
        'The adapter source and request credentials must match',
      );
    }
  }

  @override
  Future<void> init() async {
    if (_released) throw StateError('Playback adapter released');
  }

  @override
  Future<bool> recoverIfNeeded() async {
    await init();
    return proxy.recoverIfNeeded();
  }

  @override
  bool hasActiveUpstreamRequest(String original) =>
      !_released &&
      (loader.hasActiveUpstreamRead(source.key) ||
          proxy.hasActiveRequest(source.key));

  @override
  int activeUpstreamBytes(String original) =>
      _released ? 0 : loader.receivedBytesFor(source.key);

  @override
  void setActivePlayback(bool active) {
    if (_released) return;
    if (active) {
      loader.setActiveResource(source.key);
      proxy.setActiveResource(source.key);
    } else {
      loader.clearActiveResource(source.key);
    }
  }

  @override
  Map<String, String> playbackHeaders(
    Uri uri,
    Map<String, String> originHeaders,
  ) => uri == source.uri ? originHeaders : const {};
  @override
  void validatePlaybackUri(Uri uri) {
    if (_released) throw StateError('Playback adapter released');
    source.checkAccess(loader.now());
    if (uri == source.uri) source.checkRequest(loader.now());
  }

  @override
  Future<Uri> resolvePlayableUri(
    String original, {
    Map<String, String>? headers,
    bool? preferProxy,
  }) async {
    _check(original, headers);
    if (preferProxy == false) return source.uri;
    final route = await (_route ??= proxy.register(source));
    if (_released) {
      proxy.revoke(route);
      throw StateError('Playback adapter released');
    }
    return route;
  }

  @override
  bool hasFullCacheHint(String original, {Map<String, String>? headers}) {
    if (!_full || _released) return false;
    try {
      _check(original, headers);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<int> _read(
    ByteRange range,
    int revision,
    RangePriority priority,
  ) async {
    if (_released || revision != _revision) {
      throw StateError('Download cancelled');
    }
    final lease = loader.read(source, range, priority: priority);
    _downloads.add(lease);
    try {
      final info = await lease.headers;
      await lease.stream.drain<void>();
      await lease.settled;
      if (_released || revision != _revision) {
        throw StateError('Download cancelled');
      }
      return info.totalLength;
    } finally {
      lease.cancel();
      _downloads.remove(lease);
    }
  }

  @override
  Future<void> preCache(
    String original, {
    Map<String, String>? headers,
    bool downloadNow = true,
  }) async {
    _check(original, headers);
    if (!downloadNow) return;
    if (!source.mayPersist || loader.cache == null) {
      throw UnsupportedError('Preload requires an authorized persistent cache');
    }
    await _read(ByteRange(0, preloadBytes), _revision, RangePriority.prefetch);
  }

  @override
  Future<void> downloadInBackground(
    String original, {
    Map<String, String>? headers,
  }) {
    _check(original, headers);
    final pending = _download;
    if (pending != null) return pending;
    late final Future<void> task;
    task = _downloadAll(_revision).whenComplete(() {
      if (identical(_download, task)) _download = null;
    });
    _download = task;
    return task;
  }

  Future<void> _downloadAll(int revision) async {
    if (!source.mayPersist || loader.cache == null) {
      throw UnsupportedError(
        'Full download requires an authorized persistent cache',
      );
    }
    final total = await _read(
      ByteRange(0, loader.maxRangeBytes),
      revision,
      RangePriority.prefetch,
    );
    if (total > maxFullDownloadBytes) {
      throw StateError('Full download exceeds the byte budget');
    }
    for (
      var offset = loader.maxRangeBytes;
      offset < total;
      offset += loader.maxRangeBytes
    ) {
      await _read(
        ByteRange(offset, min(total, offset + loader.maxRangeBytes)),
        revision,
        RangePriority.prefetch,
      );
    }
    // Cache write failure/eviction must not turn download completion into a hit.
    _full = await _coverage(total);
    if (!_full) {
      throw StateError('Full download did not produce complete cache coverage');
    }
  }

  Future<bool> _coverage(int total) async {
    final cache = loader.cache;
    if (cache == null) return false;
    final presenceCache = cache is SpanPresenceCache
        ? cache as SpanPresenceCache
        : null;
    for (var offset = 0; offset < total; offset += loader.maxRangeBytes) {
      final range = ByteRange(
        offset,
        min(total, offset + loader.maxRangeBytes),
      );
      if (presenceCache != null) {
        final hit = await presenceCache.hasSpan(source, range);
        if (hit == null || hit.totalLength != total) return false;
      } else {
        final hit = await cache.read(source, range);
        if (hit == null || hit.info.totalLength != total) return false;
      }
    }
    return true;
  }

  @override
  Future<bool> isCached(
    String original, {
    Map<String, String>? headers,
    bool checkFull = false,
  }) async {
    _check(original, headers);
    final cache = loader.cache;
    if (cache == null || !source.mayPersist) return false;
    final int totalLength;
    if (cache is SpanPresenceCache) {
      final first = await (cache as SpanPresenceCache).hasSpan(
        source,
        ByteRange(0, preloadBytes),
      );
      if (first == null) return false;
      totalLength = first.totalLength;
    } else {
      final first = await cache.read(source, ByteRange(0, preloadBytes));
      if (first == null) return false;
      totalLength = first.info.totalLength;
    }
    if (!checkFull) return true;
    _full = await _coverage(totalLength);
    return _full;
  }

  @override
  Future<void> cancelDownloads(String original) async {
    if (Uri.parse(original) != source.uri) {
      throw ArgumentError('Unexpected source');
    }
    ++_revision;
    _full = false;
    _download = null;
    for (final lease in _downloads.toList()) {
      lease.cancel();
    }
  }

  @override
  Future<void> removeCache(String original, {bool singleFile = false}) async {
    _check(original, source.headers);
    await cancelDownloads(original);
    final cache = loader.cache;
    if (cache is! RemovableSpanCache) {
      throw UnsupportedError('Cache eviction unavailable');
    }
    loader.cancelResource(source.key);
    await (cache as RemovableSpanCache).evict(source.key);
  }

  @override
  Future<void> releasePlayback() async {
    if (_released) return;
    _released = true;
    loader.clearActiveResource(source.key);
    await cancelDownloads(source.uri.toString());
    final route = _route;
    if (route != null) {
      try {
        proxy.revoke(await route);
      } catch (_) {}
    }
  }
}
