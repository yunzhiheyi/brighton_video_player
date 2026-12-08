import 'dart:async';
import 'dart:math';

import 'package:flutter/services.dart';

import 'cache_adapter_interface.dart';
import 'resource.dart';

/// Shared handle for a bounded native prefetch job.
abstract interface class NativePrefetchHandle {
  Future<void> get done;
  Future<void> cancel();
}

/// Shared summary counters returned by a native cache lease stats query.
abstract interface class NativeCacheStatsSnapshot {
  int get totalBytes;
  int get cachedBytes;
  Map<String, Object?> toJson();
}

/// Shared lease handle for native MP4 data caches across Android and iOS.
abstract interface class NativeCacheLeaseHandle {
  Uri get playbackUri;
  MediaSource get source;
  int get contentLength;
  void checkValid();
  NativePrefetchHandle prefetch({int offset = 0, int length = 256 * 1024});
  Future<NativeCacheStatsSnapshot> stats();
  Future<void> release();
}

/// Common validation, channel argument building, stats counter checking, and
/// one-shot prewarm orchestration shared by native cache packages.
class NativeCacheChannelHelper {
  const NativeCacheChannelHelper._();

  static final RegExp _sha256Hex = RegExp(r'^[0-9a-f]{64}$');

  static Future<void> configureBudget(
    MethodChannel channel, {
    required int maxStorageBytes,
  }) async {
    if (maxStorageBytes < 1024 * 1024 ||
        maxStorageBytes > 2 * 1024 * 1024 * 1024) {
      throw ArgumentError(
        'Native cache budget must be between 1 MiB and 2 GiB',
      );
    }
    await channel
        .invokeMethod<void>('configure', {'maxStorageBytes': maxStorageBytes})
        .timeout(const Duration(seconds: 5));
  }

  static void validateProgressiveSource(MediaSource source, int contentLength) {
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
  }

  static Map<String, Object?> buildRegisterArgs(
    MediaSource source, {
    required int contentLength,
    Map<String, Object?> extra = const {},
  }) => {
    'resourceDigest': source.key.digest,
    'url': source.uri.toString(),
    'etag': source.expectedETag,
    'length': contentLength,
    'headers': source.headers,
    ...extra,
    if (source.requestExpiresAt != null)
      'requestExpiresAtMs': source.requestExpiresAt!.millisecondsSinceEpoch,
    if (source.accessExpiresAt != null)
      'accessExpiresAtMs': source.accessExpiresAt!.millisecondsSinceEpoch,
  };

  static String generatePrefetchJobId() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  static NativePrefetchHandle startPrefetchJob({
    required MethodChannel channel,
    required String token,
    required String jobId,
    required Map<String, Object?> args,
    required void Function(NativePrefetchHandle task) track,
    required void Function(NativePrefetchHandle task) untrack,
  }) {
    late final _ChannelPrefetchHandle task;
    task = _ChannelPrefetchHandle(
      () => channel
          .invokeMethod<void>('cancel', {'token': token, 'jobId': jobId})
          .timeout(const Duration(seconds: 5))
          .catchError((Object _) {}),
    );
    track(task);
    task._done = channel
        .invokeMapMethod<String, Object?>('prefetch', {
          'token': token,
          'jobId': jobId,
          ...args,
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
        .whenComplete(() => untrack(task));
    task._done.ignore();
    return task;
  }

  static (String, Map<String, int>) parseRequiredCounters(
    Map<String, Object?>? value,
    Iterable<String> keys,
  ) {
    final digest = value?['resourceDigest'];
    if (digest is! String || !_sha256Hex.hasMatch(digest)) {
      throw StateError('Invalid native cache stats');
    }
    final values = <String, int>{};
    for (final key in keys) {
      final count = value?[key];
      if (count is! int || count < 0 || count > 9e15) {
        throw StateError('Invalid native cache counters');
      }
      values[key] = count;
    }
    if (values['cachedBytes']! > values['totalBytes']!) {
      throw StateError('Invalid native cache coverage');
    }
    return (digest, values);
  }

  static Future<bool> prewarmWithLease<L extends NativeCacheLeaseHandle>({
    required Future<L> Function() register,
    required NativePrefetchHandle Function(L lease) startPrefetch,
    Future<void>? cancelled,
  }) async {
    var wasCancelled = false;
    NativePrefetchHandle? task;
    cancelled?.then<void>((_) async {
      wasCancelled = true;
      await task?.cancel();
    }).ignore();
    await Future<void>.value();
    if (wasCancelled) return false;
    final lease = await register();
    try {
      if (wasCancelled) return false;
      task = startPrefetch(lease);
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

class _ChannelPrefetchHandle implements NativePrefetchHandle {
  _ChannelPrefetchHandle(this._doCancel);
  final Future<void> Function() _doCancel;
  late Future<void> _done;
  Future<void>? _cancelFuture;

  @override
  Future<void> get done => _done;

  @override
  Future<void> cancel() => _cancelFuture ??= _doCancel();
}

/// Shared [VideoCacheAdapter] implementation backed by a [NativeCacheLeaseHandle].
abstract class BaseNativeVideoCacheAdapter<L extends NativeCacheLeaseHandle>
    implements
        VideoCacheAdapter,
        VideoCachePlaybackHeaders,
        VideoCachePlaybackPolicy,
        VideoCacheDownloadControl {
  BaseNativeVideoCacheAdapter(this.lease);

  final L lease;
  final _tasks = <NativePrefetchHandle>{};

  String get removeCacheUnsupportedMessage;

  void _check(String original, Map<String, String>? headers) {
    lease.checkValid();
    if (original != lease.playbackUri.toString() ||
        (headers?.isNotEmpty ?? false)) {
      throw ArgumentError(
        'Use the registered native source without extra headers',
      );
    }
  }

  @override
  Future<void> init() async => lease.checkValid();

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
    final result = await lease.stats();
    return checkFull
        ? result.cachedBytes == result.totalBytes
        : result.cachedBytes > 0;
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
    throw UnsupportedError(removeCacheUnsupportedMessage);
  }
}
