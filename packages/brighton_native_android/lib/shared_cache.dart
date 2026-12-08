import 'dart:async';
import 'dart:math';

import 'package:brighton_video_player_platform_interface/brighton_video_player_platform_interface.dart';
import 'package:flutter/services.dart';

const _channel = MethodChannel('brighton.dev/android_shared_cache');

typedef BrightonNativePrefetch = NativePrefetchHandle;

/// MP4-only native data cache. Register the optional Android backend first.
/// An authorized strong validator and known object length are required.
class BrightonAndroidSharedCache {
  /// Configure the process-wide disk budget before the first cache read/write.
  /// Defaults to 128 MiB. Repeating the same budget is allowed; changing an
  /// initialized cache fails rather than replacing storage under active players.
  Future<void> configure({int maxStorageBytes = 128 * 1024 * 1024}) =>
      NativeCacheChannelHelper.configureBudget(
        _channel,
        maxStorageBytes: maxStorageBytes,
      );

  Future<BrightonNativeCacheLease> register(
    MediaSource source, {
    required int contentLength,
  }) async {
    NativeCacheChannelHelper.validateProgressiveSource(source, contentLength);
    final value = await _channel
        .invokeMethod<String>(
          'register',
          NativeCacheChannelHelper.buildRegisterArgs(
            source,
            contentLength: contentLength,
          ),
        )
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
  }) => NativeCacheChannelHelper.prewarmWithLease<BrightonNativeCacheLease>(
    register: () => register(source, contentLength: contentLength),
    startPrefetch: (lease) =>
        lease.prefetch(length: min(length ?? 256 * 1024, contentLength)),
    cancelled: cancelled,
  );
}

class BrightonNativeCacheLease implements NativeCacheLeaseHandle {
  BrightonNativeCacheLease._(this.playbackUri, this.source, this.contentLength);

  /// An opaque local capability, not an HTTP gateway. Never persist or log it.
  @override
  final Uri playbackUri;
  @override
  final MediaSource source;
  @override
  final int contentLength;
  bool _released = false;
  Future<void>? _release;
  final _tasks = <NativePrefetchHandle>{};
  String get _token => playbackUri.host;

  @override
  void checkValid() {
    if (_released) throw StateError('Native source lease released');
    source.checkAccess(DateTime.now());
  }

  /// Each task is at most 256 KiB and writes in 64 KiB fragments. This does not
  /// claim playable media or decoded output. The player drives later misses.
  @override
  BrightonNativePrefetch prefetch({int offset = 0, int length = 256 * 1024}) {
    checkValid();
    if (offset < 0 ||
        length <= 0 ||
        length > 256 * 1024 ||
        offset + length > contentLength) {
      throw ArgumentError('Invalid native prefetch budget');
    }
    final id = NativeCacheChannelHelper.generatePrefetchJobId();
    return NativeCacheChannelHelper.startPrefetchJob(
      channel: _channel,
      token: _token,
      jobId: id,
      args: {'offset': offset, 'length': length},
      track: _tasks.add,
      untrack: _tasks.remove,
    );
  }

  @override
  Future<BrightonNativeCacheStats> stats() async {
    checkValid();
    final value = await _channel
        .invokeMapMethod<String, Object?>('stats', {'token': _token})
        .timeout(const Duration(seconds: 10));
    checkValid();
    final stats = BrightonNativeCacheStats._parse(value);
    if (stats.resourceDigest != source.key.digest ||
        stats.totalBytes != contentLength) {
      throw StateError('Native cache identity mismatch');
    }
    return stats;
  }

  /// Dispose the player before releasing its source. Cancellation only affects
  /// this lease's jobs/readers; other leases retain their cache and downloads.
  @override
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

class BrightonNativeCacheStats implements NativeCacheStatsSnapshot {
  BrightonNativeCacheStats._(this.resourceDigest, this._values);
  final String resourceDigest;
  final Map<String, int> _values;
  @override
  int get totalBytes => _values['totalBytes']!;
  @override
  int get cachedBytes => _values['cachedBytes']!;
  int get playbackUpstreamBytes => _values['playbackUpstreamBytes']!;
  int get prefetchUpstreamBytes => _values['prefetchUpstreamBytes']!;
  int get playbackCachedBytes => _values['playbackCachedBytes']!;
  int get prefetchCachedBytes => _values['prefetchCachedBytes']!;
  @override
  Map<String, Object?> toJson() => {
    'resourceDigest': resourceDigest,
    ..._values,
  };

  static BrightonNativeCacheStats _parse(Map<String, Object?>? value) {
    final (
      digest,
      values,
    ) = NativeCacheChannelHelper.parseRequiredCounters(value, const [
      'totalBytes',
      'cachedBytes',
      'playbackUpstreamBytes',
      'prefetchUpstreamBytes',
      'playbackCachedBytes',
      'prefetchCachedBytes',
    ]);
    return BrightonNativeCacheStats._(digest, Map.unmodifiable(values));
  }
}

/// Controller cache status/preload adapter for an existing native lease.
/// The caller owns that lease and releases it after closing all its players.
class BrightonNativeVideoCacheAdapter
    extends BaseNativeVideoCacheAdapter<BrightonNativeCacheLease> {
  BrightonNativeVideoCacheAdapter(super.lease);

  @override
  String get removeCacheUnsupportedMessage =>
      'Native storage is managed by its shared LRU budget';
}
