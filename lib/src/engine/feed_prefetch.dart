import 'dart:async';

import 'range_loader.dart';
import 'range_transport.dart';
import 'resource.dart';

enum PlaybackScene { single, feed }

class FeedPrefetchStats {
  const FeedPrefetchStats({
    required this.activations,
    required this.completed,
    required this.cancelled,
    required this.failed,
    required this.downloadedBytes,
    required this.consumedCacheBytes,
    this.consumptionTrackingTruncated = false,
  });
  final int activations;
  final int completed;
  final int cancelled;
  final int failed;

  /// Body bytes of operations initiated by this coordinator while they have
  /// prefetch priority. Includes partial requests later cancelled; shared joins
  /// are not charged twice. Excludes socket/TLS overhead.
  final int downloadedBytes;

  /// Cache bytes handed to a non-prefetch read, not decoded/visible frames.
  final int consumedCacheBytes;
  final bool consumptionTrackingTruncated;

  Map<String, Object> toJson() => {
    'activations': activations,
    'completed': completed,
    'cancelled': cancelled,
    'failed': failed,
    'observedBodyBytes': downloadedBytes,
    'consumedCacheBytes': consumedCacheBytes,
    'networkCostScope': 'initiating_prefetch_lease',
    'cacheConsumptionScope':
        'shared_loader_reads_matching_current_resource_and_tracked_receipt',
    'consumptionTrackingTruncated': consumptionTrackingTruncated,
    'maxTrackedResources': 32,
    'maxTrackedRangesPerResource': 128,
    'evidence': 'dart_body_and_cache_reads_not_socket_or_frame_coverage',
  };
}

/// At most one adjacent L2 window. Direction is an explicit choice by the
/// caller, so reversing or jumping replaces the stale target immediately.
/// No second decoder and no background full download are started.
class FeedPrefetchCoordinator {
  FeedPrefetchCoordinator(
    this.loader, {
    this.scene = PlaybackScene.feed,
    int? prefetchBytes,
  }) : prefetchBytes = prefetchBytes ?? loader.maxRangeBytes {
    if (this.prefetchBytes != loader.maxRangeBytes) {
      throw ArgumentError(
        'Prefetch and playback must use the same bounded window',
      );
    }
    _events = loader.events.listen(_observe);
  }
  final Mp4RangeLoader loader;
  final PlaybackScene scene;
  final int prefetchBytes;
  late final StreamSubscription<RangeLoadEvent> _events;
  RangeReadLease? _lease;
  final _tasks = <Future<void>>{};
  int _revision = 0;
  bool _closed = false;
  int _activations = 0,
      _completed = 0,
      _cancelled = 0,
      _failed = 0,
      _downloaded = 0,
      _consumed = 0;
  final _receipts = <String, int>{};
  final _used = <String, List<ByteRange>>{};
  bool _consumptionTruncated = false;
  final _ownedRequests = <int>{};
  String? _currentDigest;
  FeedPrefetchStats get stats => FeedPrefetchStats(
    activations: _activations,
    completed: _completed,
    cancelled: _cancelled,
    failed: _failed,
    downloadedBytes: _downloaded,
    consumedCacheBytes: _consumed,
    consumptionTrackingTruncated: _consumptionTruncated,
  );
  Future<void> get settled => Future.wait(_tasks.toList()).then<void>((_) {});

  void activate(MediaSource current, {MediaSource? next}) {
    if (_closed) throw StateError('Prefetch coordinator closed');
    current.checkAccess(loader.now());
    _currentDigest = current.key.digest;
    ++_activations;
    cancel();
    if (scene == PlaybackScene.single ||
        next == null ||
        next.key == current.key ||
        !next.mayPersist ||
        loader.cache == null) {
      return;
    }
    final revision = _revision;
    late final Future<void> task;
    task = _prefetch(next, revision).whenComplete(() => _tasks.remove(task));
    _tasks.add(task);
  }

  void cancel() {
    ++_revision;
    if (_lease != null) {
      _cancelled++;
      _lease!.cancel();
      _lease = null;
    }
  }

  Future<void> _prefetch(MediaSource source, int revision) async {
    RangeReadLease? lease;
    try {
      lease = loader.read(
        source,
        ByteRange(0, prefetchBytes),
        priority: RangePriority.prefetch,
      );
      _lease = lease;
      if (lease.startedRequest) _ownedRequests.add(lease.requestId);
      final info = await lease.headers;
      await lease.stream.drain<void>();
      await lease.settled;
      if (_closed || revision != _revision) return;
      final hit = await loader.cache!.read(source, info.range);
      if (_closed || revision != _revision) return;
      if (hit == null) {
        _failed++;
        return;
      }
      _receipts.remove(source.key.digest);
      _receipts[source.key.digest] = hit.bytes.length;
      _used[source.key.digest] = [];
      while (_receipts.length > 32) {
        final key = _receipts.keys.first;
        _receipts.remove(key);
        _used.remove(key);
        _consumptionTruncated = true;
      }
      _completed++;
    } catch (error) {
      if (!_closed && revision == _revision) {
        if (error is RangeRequestCancelled) {
          _cancelled++;
        } else {
          _failed++;
        }
      }
    } finally {
      lease?.cancel();
      if (identical(_lease, lease)) _lease = null;
    }
  }

  void _observe(RangeLoadEvent event) {
    if (event.type == RangeLoadEventType.upstreamBytes &&
        _ownedRequests.contains(event.requestId) &&
        event.priority == RangePriority.prefetch) {
      _downloaded += event.bytes;
    }
    if (const {
      RangeLoadEventType.completed,
      RangeLoadEventType.failed,
      RangeLoadEventType.cancelled,
      RangeLoadEventType.cacheHit,
    }.contains(event.type)) {
      _ownedRequests.remove(event.requestId);
    }
    if (event.type != RangeLoadEventType.cacheHit ||
        event.resourceDigest != _currentDigest ||
        event.priority == RangePriority.prefetch) {
      return;
    }
    final covered = _receipts[event.resourceDigest];
    if (covered == null) return;
    final start = event.range.start;
    final end = start + event.bytes < covered ? start + event.bytes : covered;
    if (end <= start) return;
    final old = _used[event.resourceDigest] ?? <ByteRange>[];
    final sorted = [...old, ByteRange(start, end)]
      ..sort((a, b) => a.start.compareTo(b.start));
    final merged = <ByteRange>[];
    for (final range in sorted) {
      if (merged.isEmpty || range.start > merged.last.endExclusive) {
        merged.add(range);
      } else {
        final previous = merged.removeLast();
        merged.add(
          ByteRange(
            previous.start,
            previous.endExclusive > range.endExclusive
                ? previous.endExclusive
                : range.endExclusive,
          ),
        );
      }
    }
    if (merged.length > 128) {
      _consumptionTruncated = true;
      return;
    }
    _consumed +=
        merged.fold<int>(0, (sum, range) => sum + range.length) -
        old.fold<int>(0, (sum, range) => sum + range.length);
    _used[event.resourceDigest] = merged;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    cancel();
    await settled;
    await _events.cancel();
    _ownedRequests.clear();
  }
}
