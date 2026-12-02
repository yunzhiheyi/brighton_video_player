import 'dart:async';
import 'dart:math';

import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/services.dart';

const _channel = MethodChannel('brighton.dev/android_shared_cache');

/// MP4-only native data cache. Register the optional Android backend first.
/// An authorized strong validator and known object length are required.
class BrightonAndroidSharedCache {
  /// Configure the process-wide disk budget before the first cache read/write.
  /// Defaults to 128 MiB. Repeating the same budget is allowed; changing an
  /// initialized cache fails rather than replacing storage under active players.
  Future<void> configure({int maxStorageBytes = 128 * 1024 * 1024}) async {
    if (maxStorageBytes < 1024 * 1024 ||
        maxStorageBytes > 2 * 1024 * 1024 * 1024) {
      throw ArgumentError(
        'Native cache budget must be between 1 MiB and 2 GiB',
      );
    }
    await _channel
        .invokeMethod<void>('configure', {'maxStorageBytes': maxStorageBytes})
        .timeout(const Duration(seconds: 5));
  }

  Future<BrightonNativeCacheLease> register(
    MediaSource source, {
    required int contentLength,
  }) async {
    source.checkAccess(DateTime.now());
    if (source.key.resourceKind != 'progressive' ||
        source.expectedETag == null ||
        contentLength <= 0 ||
        contentLength > 512 * 1024 * 1024 ||
        source.headers.containsKey('if-match') ||
        source.uri.hasFragment) {
      throw ArgumentError(
        'Native MP4 caching needs a strong ETag and known size',
      );
    }
    final value = await _channel
        .invokeMethod<String>('register', {
          'resourceDigest': source.key.digest,
          'url': source.uri.toString(),
          'etag': source.expectedETag,
          'length': contentLength,
          'headers': source.headers,
          if (source.requestExpiresAt != null)
            'requestExpiresAtMs':
                source.requestExpiresAt!.millisecondsSinceEpoch,
          if (source.accessExpiresAt != null)
            'accessExpiresAtMs': source.accessExpiresAt!.millisecondsSinceEpoch,
        })
        .timeout(const Duration(seconds: 5));
    final uri = Uri.tryParse(value ?? '');
    if (uri == null ||
        !RegExp(r'^brighton-cache://[0-9a-f]{48}$').hasMatch(value ?? '')) {
      throw StateError('Native cache did not return a source lease');
    }
    return BrightonNativeCacheLease._(uri, source, contentLength);
  }

  /// Prewarms the leading bytes of a video before pushing a Feed route.
  /// Releases its temporary lease on completion, cancellation, or error.
  Future<bool> prewarm(
    MediaSource source, {
    required int contentLength,
    int? length,
    Future<void>? cancelled,
  }) async {
    var wasCancelled = false;
    BrightonNativePrefetch? task;
    cancelled?.then<void>((_) async {
      wasCancelled = true;
      await task?.cancel();
    }).ignore();
    await Future<void>.value();
    if (wasCancelled) return false;
    final lease = await register(source, contentLength: contentLength);
    try {
      if (wasCancelled) return false;
      final target = min(length ?? 256 * 1024, contentLength);
      task = lease.prefetch(length: target);
      if (wasCancelled) {
        await task.cancel();
        return false;
      }
      try {
        await task.done;
      } catch (_) {
        if (wasCancelled) return false;
        rethrow;
      }
      return !wasCancelled;
    } finally {
      task = null;
      await lease.release();
    }
  }
}

class BrightonNativeCacheLease {
  BrightonNativeCacheLease._(this.playbackUri, this.source, this.contentLength);

  /// An opaque local capability, not an HTTP gateway. Never persist or log it.
  final Uri playbackUri;
  final MediaSource source;
  final int contentLength;
  bool _released = false;
  Future<void>? _release;
  final _tasks = <BrightonNativePrefetch>{};
  String get _token => playbackUri.host;
  void _check() {
    if (_released) throw StateError('Native source lease released');
    source.checkAccess(DateTime.now());
  }

  /// Each task is at most 256 KiB and writes in 64 KiB fragments. This does not
  /// claim playable media or decoded output. The player drives later misses.
  BrightonNativePrefetch prefetch({int offset = 0, int length = 256 * 1024}) {
    _check();
    if (offset < 0 ||
        length <= 0 ||
        length > 256 * 1024 ||
        offset + length > contentLength) {
      throw ArgumentError('Invalid native prefetch budget');
    }
    final random = Random.secure();
    final id = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final task = BrightonNativePrefetch._(_token, id);
    _tasks.add(task);
    task._done = _channel
        .invokeMapMethod<String, Object?>('prefetch', {
          'token': _token,
          'jobId': id,
          'offset': offset,
          'length': length,
        })
        .timeout(const Duration(seconds: 20))
        .then((result) {
          if (result?['outcome'] != 'completed') {
            throw StateError('Native prefetch did not complete');
          }
        })
        .onError<TimeoutException>((error, stack) {
          unawaited(task.cancel());
          Error.throwWithStackTrace(error, stack);
        })
        .whenComplete(() => _tasks.remove(task));
    task._done.ignore();
    return task;
  }

  Future<BrightonNativeCacheStats> stats() async {
    _check();
    final value = await _channel
        .invokeMapMethod<String, Object?>('stats', {'token': _token})
        .timeout(const Duration(seconds: 10));
    _check();
    final stats = BrightonNativeCacheStats._parse(value);
    if (stats.resourceDigest != source.key.digest ||
        stats.totalBytes != contentLength) {
      throw StateError('Native cache identity mismatch');
    }
    return stats;
  }

  /// Dispose the player before releasing its source. Cancellation only affects
  /// this lease's jobs/readers; other leases retain their cache and downloads.
  Future<void> release() => _release ??= _close();
  Future<void> _close() async {
    _released = true;
    for (final task in _tasks.toList()) {
      unawaited(task.cancel());
    }
    await _channel
        .invokeMethod<void>('release', {'token': _token})
        .timeout(const Duration(seconds: 5));
  }
}

class BrightonNativePrefetch {
  BrightonNativePrefetch._(this._token, this._id);
  final String _token, _id;
  late Future<void> _done;
  Future<void>? _cancel;
  Future<void> get done => _done;
  Future<void> cancel() => _cancel ??= _channel
      .invokeMethod<void>('cancel', {'token': _token, 'jobId': _id})
      .timeout(const Duration(seconds: 5))
      .catchError((Object _) {});
}

class BrightonNativeCacheStats {
  BrightonNativeCacheStats._(this.resourceDigest, this._values);
  final String resourceDigest;
  final Map<String, int> _values;
  int get totalBytes => _values['totalBytes']!;
  int get cachedBytes => _values['cachedBytes']!;
  int get playbackUpstreamBytes => _values['playbackUpstreamBytes']!;
  int get prefetchUpstreamBytes => _values['prefetchUpstreamBytes']!;
  int get playbackCachedBytes => _values['playbackCachedBytes']!;
  int get prefetchCachedBytes => _values['prefetchCachedBytes']!;
  Map<String, Object?> toJson() => {
    'resourceDigest': resourceDigest,
    ..._values,
  };
  static BrightonNativeCacheStats _parse(Map<String, Object?>? value) {
    final digest = value?['resourceDigest'];
    if (digest is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest)) {
      throw StateError('Invalid native cache stats');
    }
    final values = <String, int>{};
    for (final key in [
      'totalBytes',
      'cachedBytes',
      'playbackUpstreamBytes',
      'prefetchUpstreamBytes',
      'playbackCachedBytes',
      'prefetchCachedBytes',
    ]) {
      final count = value?[key];
      if (count is! int || count < 0 || count > 9e15) {
        throw StateError('Invalid native cache counters');
      }
      values[key] = count;
    }
    if (values['cachedBytes']! > values['totalBytes']!) {
      throw StateError('Invalid native cache coverage');
    }
    return BrightonNativeCacheStats._(digest, Map.unmodifiable(values));
  }
}

/// Controller cache status/preload adapter for an existing native lease.
/// The caller owns that lease and releases it after closing all its players.
class BrightonNativeVideoCacheAdapter
    implements
        VideoCacheAdapter,
        VideoCachePlaybackHeaders,
        VideoCachePlaybackPolicy,
        VideoCacheDownloadControl {
  BrightonNativeVideoCacheAdapter(this.lease);
  final BrightonNativeCacheLease lease;
  final _tasks = <BrightonNativePrefetch>{};
  void _check(String original, Map<String, String>? headers) {
    lease._check();
    if (original != lease.playbackUri.toString() ||
        (headers?.isNotEmpty ?? false)) {
      throw ArgumentError(
        'Use the registered native source without extra headers',
      );
    }
  }

  @override
  Future<void> init() async => lease._check();
  @override
  void validatePlaybackUri(Uri uri) => _check(uri.toString(), null);
  @override
  Map<String, String> playbackHeaders(
    Uri uri,
    Map<String, String> originHeaders,
  ) {
    _check(uri.toString(), originHeaders);
    return const {};
  }

  @override
  Future<Uri> resolvePlayableUri(
    String original, {
    Map<String, String>? headers,
    bool? preferProxy,
  }) async {
    _check(original, headers);
    return lease.playbackUri;
  }

  @override
  Future<bool> isCached(
    String original, {
    Map<String, String>? headers,
    bool checkFull = false,
  }) async {
    _check(original, headers);
    final stats = await lease.stats();
    return checkFull
        ? stats.cachedBytes == stats.totalBytes
        : stats.cachedBytes > 0;
  }

  @override
  Future<void> preCache(
    String original, {
    Map<String, String>? headers,
    bool downloadNow = true,
  }) async {
    _check(original, headers);
    if (!downloadNow) return;
    final task = lease.prefetch(length: min(256 * 1024, lease.contentLength));
    _tasks.add(task);
    try {
      await task.done;
    } finally {
      _tasks.remove(task);
    }
  }

  @override
  Future<void> cancelDownloads(String original) async {
    _check(original, null);
    await Future.wait(_tasks.toList().map((task) => task.cancel()));
  }

  @override
  Future<void> downloadInBackground(
    String original, {
    Map<String, String>? headers,
  }) async {
    _check(original, headers);
    throw UnsupportedError('Use explicit bounded native prefetch tasks');
  }

  @override
  Future<void> removeCache(String original, {bool singleFile = false}) async {
    _check(original, null);
    throw UnsupportedError(
      'Native storage is managed by its shared LRU budget',
    );
  }
}
