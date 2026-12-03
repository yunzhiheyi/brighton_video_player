import 'dart:async';
import 'dart:math';

import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

const _channel = MethodChannel('brighton.dev/ios_ranges');

/// MP4-only native data cache. Register the optional iOS backend first.
/// An authorized strong validator and known object length are required.
class BrightonIOSRangeCache {
  /// Configure the process-wide disk budget before the first cache read/write.
  /// Defaults to 256 MiB (64 MiB startup/metadata + 192 MiB body). Repeating the
  /// same budget is allowed; changing an initialized cache fails rather than
  /// replacing storage under active players.
  Future<void> configure({int maxStorageBytes = 256 * 1024 * 1024}) async {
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

  Future<BrightonIOSRangeLease> register(
    MediaSource source, {
    required int contentLength,
    bool selectedStartup = false,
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
          if (selectedStartup) 'selectedStartup': true,
          if (source.requestExpiresAt != null)
            'requestExpiresAtMs':
                source.requestExpiresAt!.millisecondsSinceEpoch,
          if (source.accessExpiresAt != null)
            'accessExpiresAtMs': source.accessExpiresAt!.millisecondsSinceEpoch,
        })
        .timeout(const Duration(seconds: 5));
    final uri = Uri.tryParse(value ?? '');
    if (uri == null ||
        !RegExp(
          r'^brighton-ios-range://[0-9a-f]{48}/media\.mp4$',
        ).hasMatch(value ?? '')) {
      throw StateError('Native cache did not return a source lease');
    }
    return BrightonIOSRangeLease._(uri, source, contentLength);
  }

  /// Prewarms the leading bytes of a video before pushing a Feed route.
  /// Releases its temporary lease on completion, cancellation, or error.
  Future<bool> prewarm(
    MediaSource source, {
    required int contentLength,
    int? length,
    bool includeMetadata = true,
    Future<void>? cancelled,
  }) async {
    var wasCancelled = false;
    BrightonIOSRangePrefetch? task;
    cancelled?.then<void>((_) async {
      wasCancelled = true;
      await task?.cancel();
    }).ignore();
    await Future<void>.value();
    if (wasCancelled) return false;
    final lease = await register(source, contentLength: contentLength);
    try {
      if (wasCancelled) return false;
      final defaultTarget = min(256 * 1024, contentLength);
      final target = min(length ?? defaultTarget, contentLength);
      task = lease.prefetch(
        length: target,
        includeMetadata: includeMetadata && target == defaultTarget,
      );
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

class BrightonIOSRangeLease {
  BrightonIOSRangeLease._(this.playbackUri, this.source, this.contentLength);

  /// An opaque local capability, not an HTTP gateway. Never persist or log it.
  final Uri playbackUri;
  final MediaSource source;
  final int contentLength;
  bool _released = false;
  Future<void>? _release;
  final _tasks = <BrightonIOSRangePrefetch>{};
  String get _token => playbackUri.host;
  void _check() {
    if (_released) throw StateError('Native source lease released');
    source.checkAccess(DateTime.now());
  }

  /// Reads up to 256 KiB, publishing complete 64 KiB fragments. With
  /// [includeMetadata], a head may add one missing metadata window up to 256 KiB.
  /// This never claims playable media or decoded output.
  BrightonIOSRangePrefetch prefetch({
    int offset = 0,
    int length = 256 * 1024,
    bool includeMetadata = false,
  }) {
    _check();
    if (offset < 0 ||
        length <= 0 ||
        length > 256 * 1024 ||
        offset + length > contentLength ||
        offset % 65536 != 0 ||
        (length % 65536 != 0 && offset + length != contentLength) ||
        (includeMetadata &&
            (offset != 0 || length != min(256 * 1024, contentLength)))) {
      throw ArgumentError('Invalid native prefetch budget');
    }
    final random = Random.secure();
    final id = List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final task = BrightonIOSRangePrefetch._(_token, id);
    _tasks.add(task);
    task._done = _channel
        .invokeMapMethod<String, Object?>('prefetch', {
          'token': _token,
          'jobId': id,
          'offset': offset,
          'length': length,
          if (includeMetadata) 'includeMetadata': true,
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

  Future<BrightonIOSRangeStats> stats() async {
    _check();
    final value = await _channel
        .invokeMapMethod<String, Object?>('stats', {'token': _token})
        .timeout(const Duration(seconds: 10));
    _check();
    final stats = BrightonIOSRangeStats._parse(value);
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

class BrightonIOSRangePrefetch {
  BrightonIOSRangePrefetch._(this._token, this._id);
  final String _token, _id;
  late Future<void> _done;
  Future<void>? _cancel;
  Future<void> get done => _done;
  Future<void> cancel() => _cancel ??= _channel
      .invokeMethod<void>('cancel', {'token': _token, 'jobId': _id})
      .timeout(const Duration(seconds: 5))
      .catchError((Object _) {});
}

class BrightonIOSRangeStats {
  BrightonIOSRangeStats._(
    this.resourceDigest,
    this._values,
    this.rangeRecords,
    this.transportRecords,
    this.cacheScope,
  );
  final String cacheScope;
  final List<Map<String, Object?>> rangeRecords;

  /// Per-attempt timings. connectMs includes TLS; concurrent spans overlap.
  final List<Map<String, Object?>> transportRecords;
  final String resourceDigest;
  final Map<String, int> _values;
  int get totalBytes => _values['totalBytes']!;
  int get cachedBytes => _values['cachedBytes']!;
  int get playbackUpstreamBytes => _values['playbackUpstreamBytes']!;
  int get prefetchUpstreamBytes => _values['prefetchUpstreamBytes']!;
  int get playbackCachedBytes => _values['playbackCachedBytes']!;
  int get prefetchCachedBytes => _values['prefetchCachedBytes']!;
  int get providedBytes => _values['providedBytes']!;
  int get playbackSharedBytes => _values['playbackSharedBytes']!;
  Map<String, Object?> toJson() => {
    'resourceDigest': resourceDigest,
    ..._values,
    'rangeRecords': rangeRecords,
    'transportRecords': transportRecords,
    'cacheScope': cacheScope,
  };
  static BrightonIOSRangeStats _parse(Map<String, Object?>? value) {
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
      'providedBytes',
      'playbackSharedBytes',
      'loadingRequests',
      'cancelledRequests',
      'droppedRangeRecords',
    ]) {
      final count = value?[key];
      if (count is! int || count < 0 || count > 9e15) {
        throw StateError('Invalid native cache counters');
      }
      values[key] = count;
    }
    for (final key in [
      'playbackHttpRequests',
      'prefetchHttpRequests',
      'rangeMimeOverrides',
      'transportRetries',
      'transportQueueWaitMs',
      'transportHeaderWaitMs',
      'transportFirstByteWaitMs',
      'lastHTTPStatus',
      'lastTransportError',
      'backgroundYields',
      'publishedCacheWakeups',
      'startupWindowUses',
      'startupWindowMaxBytes',
      'peakTransportBufferedBytes',
      'diskReadBytes',
      'diskCachedBytes',
      'memoryCachedBytes',
      'diskResidentBytes',
      'droppedTransportRecords',
      'sessionRotations',
    ]) {
      final count = value?[key];
      if (count == null) continue;
      if (count is! int || count < 0 || count > 9e15) {
        throw StateError('Invalid native range diagnostics');
      }
      values[key] = count;
    }
    if (values['cachedBytes']! > values['totalBytes']! ||
        (values['diskCachedBytes'] ?? 0) > values['totalBytes']! ||
        (values['memoryCachedBytes'] ?? 0) > values['totalBytes']!) {
      throw StateError('Invalid native cache coverage');
    }
    final rawRecords = value?['rangeRecords'];
    if (rawRecords is! List ||
        rawRecords.length > 64 ||
        ![
          'process_memory_only',
          'memory_and_disk',
        ].contains(value?['cacheScope'])) {
      throw StateError('Invalid native range records');
    }
    final records = <Map<String, Object?>>[];
    for (final raw in rawRecords) {
      if (raw is! Map) throw StateError('Invalid native range record');
      final start = raw['startOffset'],
          end = raw['endOffset'],
          bytes = raw['respondedBytes'];
      if (start is! int ||
          end is! int ||
          bytes is! int ||
          start < 0 ||
          end < start ||
          end > values['totalBytes']! ||
          bytes < 0 ||
          bytes > end - start ||
          !['completed', 'cancelled', 'failed'].contains(raw['status']) ||
          (raw['status'] == 'completed' && bytes != end - start)) {
        throw StateError('Incomplete native range claimed complete');
      }
      records.add(
        Map.unmodifiable({
          'startOffset': start,
          'endOffset': end,
          'respondedBytes': bytes,
          'status': raw['status'],
          if (raw['failureReason'] is String &&
              RegExp(
                r'^[a-z_]{1,64}$',
              ).hasMatch(raw['failureReason'] as String))
            'failureReason': raw['failureReason'],
        }),
      );
    }
    final rawTransport = value?['transportRecords'] ?? const <Object?>[];
    if (rawTransport is! List || rawTransport.length > 64) {
      throw StateError('Invalid native transport records');
    }
    Map<String, Object?> timings(Map raw, List<String> keys) => {
      for (final key in keys)
        if (raw[key] is num &&
            (raw[key] as num).isFinite &&
            (raw[key] as num) >= 0 &&
            (raw[key] as num) <= 9e15)
          key: raw[key],
    };
    final transport = <Map<String, Object?>>[];
    for (final raw in rawTransport) {
      if (raw is! Map ||
          raw['startOffset'] is! int ||
          raw['endOffset'] is! int ||
          (raw['startOffset'] as int) < 0 ||
          (raw['endOffset'] as int) <= (raw['startOffset'] as int) ||
          (raw['endOffset'] as int) > values['totalBytes']! ||
          !['playback', 'prefetch'].contains(raw['purpose']) ||
          raw['transactions'] is! List ||
          (raw['transactions'] as List).length > 4) {
        throw StateError('Invalid native transport attempt');
      }
      transport.add(
        Map.unmodifiable({
          ...timings(raw, [
            'requestId',
            'attempt',
            'startOffset',
            'endOffset',
            'queuedUptimeMs',
            'startedUptimeMs',
            'headersUptimeMs',
            'firstBodyUptimeMs',
            'completedUptimeMs',
            'startedEpochMs',
            'responseEpochMs',
            'bytesReceived',
            'statusCode',
            'errorCode',
          ]),
          if (raw['cdnResponse'] is Map)
            'cdnResponse': Map<String, Object?>.unmodifiable({
              ...timings(raw['cdnResponse'] as Map, ['ageSeconds']),
              for (final spec in const {
                'qnmCache': r'^[A-Za-z,_ -]{1,80}$',
                'qiniuRequestId': r'^[A-Za-z0-9_-]{1,128}$',
                'qiniuMiddleRequestId': r'^[A-Za-z0-9_-]{1,128}$',
                'qiniuZone': r'^[A-Za-z0-9_-]{1,16}$',
              }.entries)
                if ((raw['cdnResponse'] as Map)[spec.key] is String &&
                    RegExp(
                      spec.value,
                    ).hasMatch((raw['cdnResponse'] as Map)[spec.key] as String))
                  spec.key: (raw['cdnResponse'] as Map)[spec.key],
            }),
          'purpose': raw['purpose'],
          if (raw['playbackAtStart'] is bool)
            'playbackAtStart': raw['playbackAtStart'],
          'transactions': [
            for (final tx in (raw['transactions'] as List).whereType<Map>())
              Map<String, Object?>.unmodifiable({
                ...timings(tx, [
                  'dnsMs',
                  'connectMs',
                  'tlsMs',
                  'requestToResponseMs',
                  'responseBodyMs',
                  'requestUptimeMs',
                  'responseUptimeMs',
                  'fetchType',
                ]),
                if (tx['reusedConnection'] is bool)
                  'reusedConnection': tx['reusedConnection'],
                if (tx['proxyConnection'] is bool)
                  'proxyConnection': tx['proxyConnection'],
                if (tx['protocolName'] is String &&
                    RegExp(
                      r'^[a-zA-Z0-9/_.-]{1,24}$',
                    ).hasMatch(tx['protocolName'] as String))
                  'protocolName': tx['protocolName'],
              }),
          ],
        }),
      );
    }
    return BrightonIOSRangeStats._(
      digest,
      Map.unmodifiable(values),
      List.unmodifiable(records),
      List.unmodifiable(transport),
      value!['cacheScope'] as String,
    );
  }
}

/// Controller cache status/preload adapter for an existing native lease.
/// The caller owns that lease and releases it after closing all its players.
class BrightonIOSVideoCacheAdapter
    implements
        VideoCacheAdapter,
        VideoCachePlaybackHeaders,
        VideoCachePlaybackPolicy,
        VideoCacheDownloadControl {
  BrightonIOSVideoCacheAdapter(this.lease);
  final BrightonIOSRangeLease lease;
  final _tasks = <BrightonIOSRangePrefetch>{};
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
    throw UnsupportedError('Native cache is managed by its shared LRU budgets');
  }
}

/// A preparation receipt has no output/visible-frame evidence and never plays.
class BrightonIOSPreroll {
  static int _ticket = 0;
  static int _id(VideoPlayerController player) {
    // Pinned to video_player 2.14.1, isolated like the optional frame adapter.
    // ignore: invalid_use_of_visible_for_testing_member
    return player.playerId;
  }

  BrightonIOSPrerollTask prepare(
    VideoPlayerController player, {
    required BrightonIOSRangeLease lease,
    required Duration target,
  }) {
    lease._check();
    if (target < Duration.zero || target.inMilliseconds > 9e12) {
      throw ArgumentError('Invalid preroll target');
    }
    final task = BrightonIOSPrerollTask._(_id(player), ++_ticket);
    task._done = _channel
        .invokeMapMethod<String, Object?>('preroll', {
          'playerId': task.playerId,
          'ticket': task.ticket,
          'resourceDigest': lease.source.key.digest,
          'targetMs': target.inMilliseconds,
        })
        .timeout(const Duration(seconds: 10))
        .then((raw) {
          if (raw == null ||
              ![
                'ready',
                'cancelled',
                'interrupted',
                'unavailable',
                'stale',
                'timed_out',
              ].contains(raw['outcome'])) {
            throw StateError('Invalid preroll reply');
          }
          if (raw['outcome'] == 'ready') {
            if (raw['ticket'] != task.ticket ||
                raw['playerId'] != task.playerId ||
                raw['resourceDigest'] != lease.source.key.digest ||
                raw['targetMs'] != target.inMilliseconds ||
                raw['revision'] is! int ||
                (raw['revision'] as int) < 0 ||
                raw['evidence'] != 'preroll_prepared_not_output' ||
                raw['rate'] != 0 ||
                raw['positionMs'] is! num ||
                !(raw['positionMs'] as num).isFinite ||
                ((raw['positionMs'] as num) - target.inMilliseconds).abs() >
                    200 ||
                raw.containsKey('ptsMs')) {
              throw StateError('Preroll reply does not match its request');
            }
            lease._check();
          }
          return Map<String, Object?>.unmodifiable({
            for (final key in [
              'outcome',
              'ticket',
              'revision',
              'playerId',
              'resourceDigest',
              'targetMs',
              'positionMs',
              'rate',
              'evidence',
            ])
              if (raw.containsKey(key)) key: raw[key],
          });
        })
        .onError<TimeoutException>((error, stack) {
          unawaited(task.cancel());
          Error.throwWithStackTrace(error, stack);
        });
    task._done.ignore();
    return task;
  }

  Future<Map<String, Object?>?> current(VideoPlayerController player) async {
    final raw = await _channel
        .invokeMapMethod<String, Object?>('readPreroll', {
          'playerId': _id(player),
        })
        .timeout(const Duration(seconds: 2));
    if (raw == null || raw['outcome'] == 'unavailable') return null;
    final digest = raw['resourceDigest'],
        target = raw['targetMs'],
        position = raw['positionMs'];
    if (raw['outcome'] != 'ready' ||
        raw['playerId'] != _id(player) ||
        raw['ticket'] is! int ||
        raw['revision'] is! int ||
        (raw['ticket'] as int) <= 0 ||
        (raw['revision'] as int) < 0 ||
        digest is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(digest) ||
        target is! num ||
        !target.isFinite ||
        target < 0 ||
        target > 9e12 ||
        position is! num ||
        !position.isFinite ||
        (position - target).abs() > 200 ||
        raw['rate'] != 0 ||
        raw['evidence'] != 'preroll_prepared_not_output' ||
        raw.containsKey('ptsMs')) {
      throw StateError('Invalid current preroll receipt');
    }
    return Map<String, Object?>.unmodifiable({
      for (final key in [
        'outcome',
        'ticket',
        'revision',
        'playerId',
        'resourceDigest',
        'targetMs',
        'positionMs',
        'rate',
        'evidence',
      ])
        key: raw[key],
    });
  }
}

class BrightonIOSPrerollTask {
  BrightonIOSPrerollTask._(this.playerId, this.ticket);
  final int playerId, ticket;
  late Future<Map<String, Object?>> _done;
  Future<void>? _cancel;
  Future<Map<String, Object?>> get done => _done;
  Future<void> cancel() => _cancel ??= _channel
      .invokeMethod<void>('cancelPreroll', {
        'playerId': playerId,
        'ticket': ticket,
      })
      .timeout(const Duration(seconds: 2))
      .catchError((Object _) {});
}
