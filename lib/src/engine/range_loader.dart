import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'range_protocol.dart';
import 'range_transport.dart';
import 'resource.dart';
import 'span_cache.dart';

enum RangePriority { seek, playback, prefetch }

enum RangeLoadEventType {
  queued,
  cacheHit,
  requestStarted,
  headersReceived,
  upstreamFirstByte,
  upstreamBytes,
  consumerFirstByteQueued,
  completed,
  cancelled,
  failed,
  cacheReadFailed,
  cacheWriteFailed,
}

/// Closed categories only: never includes transport exception text or URLs.
enum RangeLoadFailure {
  cancelled,
  timeout,
  accessExpired,
  requestExpired,
  representationChanged,
  rangeNotSupported,
  rangeNotSatisfiable,
  protocol,

  /// Unclassified upstream/loader errors; this does not prove a network cause.
  transport,
}

class RangeLoadEvent {
  const RangeLoadEvent({
    required this.type,
    required this.elapsed,
    required this.resourceDigest,
    required this.range,
    this.bytes = 0,
    this.priority = RangePriority.playback,
    this.requestId,
    this.failure,
  });
  final RangeLoadEventType type;
  final Duration elapsed;
  final String resourceDigest;
  final ByteRange range;
  final int bytes;
  final RangePriority priority;
  final int? requestId;
  final RangeLoadFailure? failure;
}

/// A lease is returned synchronously. Listen to bytes after awaiting headers, or
/// cancel it. Cancelling this lease does not abort another subscriber's request.
class RangeReadLease {
  RangeReadLease._(this._read, this._source, this.startedRequest) {
    _headers.future.ignore();
    _done.future.ignore();
    _controller = StreamController<List<int>>(
      onListen: () {
        _listening = true;
        _read._wakeDemand();
        _pump();
      },
      onPause: () {
        _paused = true;
      },
      onResume: () {
        _paused = false;
        _read._wakeDemand();
        _pump();
      },
      onCancel: _release,
    );
  }
  final _SharedRead _read;
  final MediaSource _source;

  /// Only the lease that created this shared operation owns its network cost.
  final bool startedRequest;
  int get requestId => _read.sequence;
  bool get fromCache => _read._fromCache;
  final _headers = Completer<RangeResponseInfo>();
  final _done = Completer<void>();
  late final StreamController<List<int>> _controller;
  int _cursor = 0;
  bool _listening = false;
  bool _paused = false;
  bool _ended = false;
  bool _released = false;
  bool _firstByte = false;
  Future<RangeResponseInfo> get headers => _headers.future;
  Stream<List<int>> get stream => _controller.stream;

  /// Bytes have passed protocol validation, not necessarily been persisted.
  Future<void> get done => _done.future;

  /// Upstream teardown and any bounded cache commit have finished. A cache
  /// failure is reported through events; this is not a durability guarantee.
  Future<void> get settled => _read._settled.future;

  void cancel() {
    if (_released) return;
    _fail(RangeRequestCancelled(), StackTrace.current);
    _release();
  }

  void _release() {
    if (_released) return;
    _released = true;
    _read._leases.remove(this);
    _read.owner._leases.remove(this);
    _read._wakeDemand();
    if (_read._leases.isEmpty && !_read._finished) _read._abort();
  }

  void _setInfo(RangeResponseInfo info) {
    if (!_headers.isCompleted && !_released) _headers.complete(info);
  }

  void _pump() {
    if (_released || _ended) return;
    if (_read._info != null) _setInfo(_read._info!);
    if (!_listening || _paused) return;
    try {
      _source.checkAccess(_read.owner.now());
      while (_cursor < _read._history.length && !_released && !_paused) {
        final bytes = _read._history[_cursor++];
        _controller.add(bytes);
        if (!_firstByte) {
          _firstByte = true;
          _read._record(
            RangeLoadEventType.consumerFirstByteQueued,
            bytes: bytes.length,
          );
        }
      }
      if (_read._error != null) {
        _fail(_read._error!, _read._stack ?? StackTrace.current);
      } else if (_read._finished && _cursor == _read._history.length) {
        _ended = true;
        if (!_done.isCompleted) _done.complete();
        unawaited(_controller.close());
        _release();
      }
    } catch (error, stack) {
      _fail(error, stack);
    }
  }

  void _fail(Object error, StackTrace stack) {
    if (_ended) return;
    _ended = true;
    if (!_headers.isCompleted) _headers.completeError(error, stack);
    if (!_done.isCompleted) _done.completeError(error, stack);
    _controller.addError(error, stack);
    unawaited(_controller.close());
    _release();
  }
}

/// Bounded MP4 reads with reference-counted sharing and a priority queue.
/// A read buffers at most maxRangeBytes for late subscribers/cache publication;
/// active plus paused leases and queued work have independent count budgets.
class Mp4RangeLoader {
  Mp4RangeLoader({
    required this.transport,
    this.cache,
    this.maxConcurrent = 2,
    this.maxQueued = 12,
    this.maxLeases = 16,
    this.maxRangeBytes = 1024 * 1024,
    this.requestTimeout = const Duration(seconds: 30),
    this.prefetchYieldCooldown = const Duration(milliseconds: 500),
    DateTime Function()? now,
  }) : now = now ?? DateTime.now {
    if (maxConcurrent <= 0 ||
        maxQueued <= 0 ||
        maxLeases <= 0 ||
        maxRangeBytes <= 0 ||
        requestTimeout <= Duration.zero ||
        prefetchYieldCooldown < Duration.zero) {
      throw ArgumentError('Invalid range loader budgets');
    }
  }
  final RangeTransport transport;
  final SpanCache? cache;
  final int maxConcurrent;
  final int maxQueued;
  final int maxLeases;
  final int maxRangeBytes;
  final Duration requestTimeout;
  final Duration prefetchYieldCooldown;
  final DateTime Function() now;
  final _clock = Stopwatch()..start();
  final _events = StreamController<RangeLoadEvent>.broadcast();
  final _inflight = <String, _SharedRead>{};
  final _runningReads = <_SharedRead>{};
  final _queue = <_SharedRead>[];
  final _leases = <RangeReadLease>{};
  final _representations = <String, RangeResponseInfo>{};
  final _quarantined = <String>{};
  final _quarantineTasks = <String, Future<void>>{};
  final _completedBytesByKey = <String, int>{};
  final _tasks = <Future<void>>{};
  final _prefetchTurnWaiters = <_PrefetchTurnWaiter>{};
  _SharedRead? _cachedSeekProbe;
  int _active = 0;
  int _sequence = 0;
  bool _closed = false;
  String? _activeResourceDigest;
  Duration? _prefetchYieldUntil;
  Timer? _prefetchResumeTimer;
  Stream<RangeLoadEvent> get events => _events.stream;
  int get activeReads => _active;
  int get queuedReads => _queue.length;
  int get activeLeases => _leases.length;

  /// Returns true when [key] is the active playback resource, or when no
  /// explicit active resource has been designated.
  bool isActiveResource(ResourceKey key) =>
      _activeResourceDigest == null || _activeResourceDigest == key.digest;

  /// Designates [key] as the active playback resource. Reads belonging to
  /// other resources are demoted to [RangePriority.prefetch] so paused
  /// prewarmed neighbors cannot starve the active player.
  void setActiveResource(ResourceKey? key) {
    final nextDigest = key?.digest;
    final switched = _activeResourceDigest != nextDigest;
    _activeResourceDigest = nextDigest;
    if (switched) {
      _prefetchYieldUntil = null;
      _prefetchResumeTimer?.cancel();
      _prefetchResumeTimer = null;
      if (nextDigest == null) {
        for (final waiter in _prefetchTurnWaiters.toList()) {
          waiter.complete();
        }
      } else {
        for (final waiter in _prefetchTurnWaiters.toList()) {
          if (waiter.digest == nextDigest) waiter.complete();
        }
      }
    }
    if (_activeResourceDigest == null) {
      if (switched && _queue.isNotEmpty) scheduleMicrotask(_schedule);
      return;
    }
    var changed = switched;
    for (final read in _inflight.values) {
      if (read.source.key.digest == _activeResourceDigest) {
        if (read.priority > read.originalPriority) {
          read.priority = read.originalPriority;
          changed = true;
        }
      } else if (read.priority < RangePriority.prefetch.index) {
        read.priority = RangePriority.prefetch.index;
        changed = true;
      }
    }
    if (changed && _queue.isNotEmpty) {
      scheduleMicrotask(_schedule);
    }
  }

  /// Clears active-resource designation only if [key] currently holds it.
  void clearActiveResource(ResourceKey key) {
    if (_activeResourceDigest == key.digest) {
      setActiveResource(null);
    }
  }

  /// Waits for a bounded backoff and yield window before a preempted non-active
  /// prefetch retries. Completes immediately if [key] becomes active, if the
  /// loader closes, or when [cancelSignal] completes.
  Future<void> waitForPrefetchTurn(
    ResourceKey key, {
    required Duration minDelay,
    Future<void>? cancelSignal,
  }) {
    if (_closed || isActiveResource(key)) return Future<void>.value();
    var delay = minDelay;
    if (_prefetchYieldUntil != null) {
      final remaining = _prefetchYieldUntil! - _clock.elapsed;
      if (remaining > delay) delay = remaining;
    }
    if (delay <= Duration.zero) return Future<void>.value();
    final completer = Completer<void>();
    late final _PrefetchTurnWaiter waiter;
    final timer = Timer(delay, () => waiter.complete());
    waiter = _PrefetchTurnWaiter(
      digest: key.digest,
      complete: () {
        timer.cancel();
        _prefetchTurnWaiters.remove(waiter);
        if (!completer.isCompleted) completer.complete();
      },
    );
    _prefetchTurnWaiters.add(waiter);
    cancelSignal?.whenComplete(waiter.complete);
    return completer.future;
  }

  /// Returns true when [key] currently has a live, non-errored range read
  /// in-flight or queued with active consumers.
  bool hasActiveUpstreamRead(ResourceKey key) => _inflight.values.any(
    (read) =>
        read.source.key == key &&
        !read._finished &&
        read._error == null &&
        read._leases.isNotEmpty,
  );

  /// Cumulative bytes delivered for [key] across active and completed reads.
  int receivedBytesFor(ResourceKey key) {
    var total = _completedBytesByKey[key.digest] ?? 0;
    for (final read in _inflight.values) {
      if (read.source.key == key && !read._finished) {
        total += read._receivedBytes;
      }
    }
    return total;
  }

  void cancelResource(ResourceKey key) {
    for (final waiter in _prefetchTurnWaiters.toList()) {
      if (waiter.digest == key.digest) waiter.complete();
    }
    for (final lease in _leases.toList()) {
      if (lease._source.key == key) lease.cancel();
    }
  }

  RangeReadLease read(
    MediaSource source,
    ByteRange range, {
    RangePriority priority = RangePriority.playback,
  }) {
    if (_closed) throw StateError('Range loader is closed');
    if (range.length > maxRangeBytes) {
      throw ArgumentError('Range exceeds the read budget');
    }
    source.checkAccess(now());
    if (_quarantined.contains(source.key.digest)) throw RepresentationChanged();
    if (_leases.length >= maxLeases) {
      throw StateError('Media lease budget exhausted');
    }
    final effectivePriority = isActiveResource(source.key)
        ? priority
        : RangePriority.prefetch;
    final id =
        '${source.requestFingerprint}:${range.start}:${range.endExclusive}';
    var shared = _inflight[id];
    var startedRequest = false;
    if (shared == null || shared._error != null) {
      startedRequest = true;
      if (_queue.length >= maxQueued) {
        throw StateError('Media queue budget exhausted');
      }
      shared = _SharedRead(
        this,
        id,
        source,
        range,
        effectivePriority.index,
        priority.index,
        _sequence++,
      );
      _inflight[id] = shared;
      _queue.add(shared);
      shared._record(RangeLoadEventType.queued);
    } else {
      shared.originalPriority = min(shared.originalPriority, priority.index);
      shared.priority = min(shared.priority, effectivePriority.index);
    }
    final lease = RangeReadLease._(shared, source, startedRequest);
    shared._leases.add(lease);
    _leases.add(lease);
    if (shared._info != null) lease._setInfo(shared._info!);
    if (_active >= maxConcurrent &&
        _shouldPreemptPrefetch(source, effectivePriority)) {
      _preemptOnePrefetch();
    }
    scheduleMicrotask(_schedule);
    return lease;
  }

  bool _hasInFlightReadFor(ResourceKey key) =>
      _runningReads.any((read) => read.source.key == key && !read._finished);

  int _activeNonActiveCount() {
    final activeDigest = _activeResourceDigest;
    if (activeDigest == null) return 0;
    var count = 0;
    for (final read in _runningReads) {
      if (read.source.key.digest != activeDigest) count++;
    }
    return count;
  }

  bool _shouldPreemptPrefetch(MediaSource source, RangePriority priority) {
    if (priority == RangePriority.seek) return true;
    if (priority == RangePriority.playback) {
      return !_hasInFlightReadFor(source.key);
    }
    return false;
  }

  void _preemptOnePrefetch() {
    for (final candidate in _runningReads.toList()) {
      if (candidate.priority == RangePriority.prefetch.index &&
          !candidate._finished) {
        if (_activeResourceDigest != null &&
            candidate.source.key.digest != _activeResourceDigest &&
            prefetchYieldCooldown > Duration.zero) {
          final until = _clock.elapsed + prefetchYieldCooldown;
          if (_prefetchYieldUntil == null || until > _prefetchYieldUntil!) {
            _prefetchYieldUntil = until;
          }
        }
        candidate._abort(preempted: true);
        break;
      }
    }
  }

  void _armPrefetchResumeTimer() {
    final until = _prefetchYieldUntil;
    if (until == null || _closed) return;
    final remaining = until - _clock.elapsed;
    if (remaining <= Duration.zero) {
      _prefetchYieldUntil = null;
      return;
    }
    if (_prefetchResumeTimer?.isActive ?? false) return;
    _prefetchResumeTimer = Timer(remaining, () {
      _prefetchResumeTimer = null;
      if (!_closed) _schedule();
    });
  }

  bool _canStart(_SharedRead read) {
    final activeDigest = _activeResourceDigest;
    if (activeDigest == null || read.source.key.digest == activeDigest) {
      return true;
    }
    if (_prefetchYieldUntil != null) {
      if (_clock.elapsed < _prefetchYieldUntil!) {
        _armPrefetchResumeTimer();
        return false;
      }
      _prefetchYieldUntil = null;
    }
    // Keep at least one concurrency slot available for the active resource so
    // non-active neighbor prefetches (including cancelled requests awaiting
    // upstream teardown) can never starve active playback or local cache hits.
    if (maxConcurrent > 1 && _activeNonActiveCount() >= maxConcurrent - 1) {
      return false;
    }
    return true;
  }

  int _nextRunnableIndex() {
    for (var i = 0; i < _queue.length; i++) {
      final read = _queue[i];
      if (identical(read, _cachedSeekProbe)) continue;
      if (read._leases.isEmpty || _canStart(read)) return i;
    }
    return -1;
  }

  void _schedule() {
    if (_closed) return;
    _queue.sort(
      (a, b) => a.priority == b.priority
          ? a.sequence.compareTo(b.sequence)
          : a.priority.compareTo(b.priority),
    );
    if (_active >= maxConcurrent && _queue.isNotEmpty) {
      _probeCachedSeek();
      final head = _queue.first;
      if (_shouldPreemptPrefetch(
        head.source,
        RangePriority.values[head.priority],
      )) {
        _preemptOnePrefetch();
      }
    }
    while (_active < maxConcurrent && _queue.isNotEmpty) {
      final index = _nextRunnableIndex();
      if (index < 0) break;
      final read = _queue.removeAt(index);
      if (read._leases.isEmpty) {
        _remove(read);
        continue;
      }
      _active++;
      _runningReads.add(read);
      late final Future<void> task;
      task = read._run().whenComplete(() {
        _runningReads.remove(read);
        _active--;
        _remove(read);
        _tasks.remove(task);
        _schedule();
      });
      _tasks.add(task);
    }
  }

  void _probeCachedSeek() {
    if (cache == null || _cachedSeekProbe != null) return;
    final index = _queue.indexWhere(
      (read) =>
          read.priority == RangePriority.seek.index &&
          read.source.mayPersist &&
          read._leases.isNotEmpty &&
          !read._cacheProbed,
    );
    if (index < 0) return;
    final read = _queue[index];
    _cachedSeekProbe = read;
    late final Future<void> task;
    task = read._probeCache().whenComplete(() {
      _cachedSeekProbe = null;
      if (read._finished) {
        _remove(read);
        if (!read._settled.isCompleted) read._settled.complete();
      }
      _tasks.remove(task);
      _schedule();
    });
    _tasks.add(task);
  }

  void _remove(_SharedRead read) {
    _queue.remove(read);
    if (identical(_inflight[read.id], read)) _inflight.remove(read.id);
  }

  void _verify(MediaSource source, RangeResponseInfo info) {
    final key = source.key.digest;
    if (_quarantined.contains(key)) throw RepresentationChanged();
    final known = _representations[key];
    if ((source.expectedETag != null && source.expectedETag != info.etag) ||
        (known != null &&
            (known.totalLength != info.totalLength ||
                (known.etag != null && known.etag != info.etag)))) {
      throw RepresentationChanged();
    }
    _representations[key] = info;
  }

  Future<void> _quarantine(ResourceKey key, StackTrace stack) {
    final digest = key.digest;
    final first = _quarantined.add(digest);
    // Fail other ranges immediately; disk invalidation must not leave them
    // streaming bytes from a representation that can no longer be stitched.
    for (final read in _inflight.values.toList()) {
      if (read.source.key == key) {
        read._fail(RepresentationChanged(), stack);
      }
    }
    if (!first) return _quarantineTasks[digest] ?? Future<void>.value();
    final task = () async {
      try {
        await cache?.invalidate(key);
      } catch (_) {
        // The in-memory quarantine still prevents further reads in this loader.
      }
    }();
    _quarantineTasks[digest] = task;
    return task;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _prefetchYieldUntil = null;
    _prefetchResumeTimer?.cancel();
    _prefetchResumeTimer = null;
    for (final waiter in _prefetchTurnWaiters.toList()) {
      waiter.complete();
    }
    for (final lease in _leases.toList()) {
      lease.cancel();
    }
    _queue.clear();
    transport.close();
    await Future.wait(_tasks.toList());
    await _events.close();
  }
}

class _PrefetchTurnWaiter {
  _PrefetchTurnWaiter({required this.digest, required this.complete});
  final String digest;
  final void Function() complete;
}

class _SharedRead {
  _SharedRead(
    this.owner,
    this.id,
    this.source,
    this.range,
    this.priority,
    this.originalPriority,
    this.sequence,
  );
  final Mp4RangeLoader owner;
  final String id;
  final MediaSource source;
  final ByteRange range;
  int priority;
  int originalPriority;
  final int sequence;
  final _leases = <RangeReadLease>{};
  final _settled = Completer<void>();
  final _history = <Uint8List>[];
  RangeResponseInfo? _info;
  RangeTransportOperation? _operation;
  StreamIterator<List<int>>? _iterator;
  Completer<void>? _demand;
  bool _finished = false;
  bool _fromCache = false;
  bool _cacheProbed = false;
  int _receivedBytes = 0;
  Object? _error;
  StackTrace? _stack;
  Timer? _deadline;

  void _record(
    RangeLoadEventType type, {
    int bytes = 0,
    RangeLoadFailure? failure,
  }) {
    if (!owner._events.isClosed) {
      owner._events.add(
        RangeLoadEvent(
          type: type,
          elapsed: owner._clock.elapsed,
          resourceDigest: source.key.digest,
          range: range,
          bytes: bytes,
          priority: RangePriority.values[priority],
          requestId: sequence,
          failure: failure,
        ),
      );
    }
  }

  void _wakeDemand() {
    if (_demand != null && !_demand!.isCompleted) _demand!.complete();
    _demand = null;
  }

  Future<void> _awaitDemand() async {
    while (_error == null &&
        !_leases.any((l) => l._listening && !l._paused && !l._released)) {
      if (_leases.isEmpty) throw RangeRequestCancelled();
      _demand ??= Completer<void>();
      await _demand!.future;
    }
    _check();
  }

  void _check() {
    if (_error != null) throw _error!;
    if (_leases.isEmpty || owner._closed) throw RangeRequestCancelled();
    source.checkAccess(owner.now());
  }

  void _pump() {
    for (final lease in _leases.toList()) {
      lease._pump();
    }
  }

  void _setInfo(RangeResponseInfo info) {
    owner._verify(source, info);
    _info = info;
    for (final lease in _leases.toList()) {
      lease._setInfo(info);
    }
  }

  void _fail(Object error, StackTrace stack) {
    if (_finished) return;
    _error = error;
    _stack = stack;
    _finished = true;
    for (final lease in _leases.toList()) {
      lease._fail(error, stack);
    }
    _record(
      error is RangeRequestCancelled
          ? RangeLoadEventType.cancelled
          : RangeLoadEventType.failed,
      failure: switch (error) {
        RangeRequestCancelled() => RangeLoadFailure.cancelled,
        TimeoutException() => RangeLoadFailure.timeout,
        MediaAccessExpired() => RangeLoadFailure.accessExpired,
        MediaRequestExpired() => RangeLoadFailure.requestExpired,
        RepresentationChanged() => RangeLoadFailure.representationChanged,
        RangeNotSupported() => RangeLoadFailure.rangeNotSupported,
        RangeNotSatisfiable() => RangeLoadFailure.rangeNotSatisfiable,
        RangeProtocolException() => RangeLoadFailure.protocol,
        _ => RangeLoadFailure.transport,
      },
    );
    _wakeDemand();
    _operation?.cancel();
    final iterator = _iterator;
    if (iterator != null) {
      unawaited(
        iterator.cancel().catchError((Object error, StackTrace stack) {
          if (error is! RangeRequestCancelled) {
            Error.throwWithStackTrace(error, stack);
          }
        }),
      );
    }
  }

  void _abort({bool preempted = false}) {
    _fail(RangeRequestCancelled(preempted: preempted), StackTrace.current);
    if (owner._queue.contains(this)) {
      owner._remove(this);
      if (!_settled.isCompleted) _settled.complete();
    }
  }

  Future<CachedRange?> _readCache() async {
    try {
      final cache = owner.cache;
      if (cache is PrioritizedSpanCache) {
        return await (cache as PrioritizedSpanCache).readWithPriority(
          source,
          range,
          highPriority: priority != RangePriority.prefetch.index,
        );
      }
      return await cache?.read(source, range);
    } on MediaAccessExpired {
      rethrow;
    } on RepresentationChanged {
      rethrow;
    } catch (_) {
      _record(RangeLoadEventType.cacheReadFailed);
      return null;
    }
  }

  void _completeCacheHit(CachedRange hit) {
    _fromCache = true;
    _setInfo(hit.info);
    _history.add(hit.bytes);
    _receivedBytes = hit.bytes.length;
    owner._completedBytesByKey.update(
      source.key.digest,
      (bytes) => bytes + hit.bytes.length,
      ifAbsent: () => hit.bytes.length,
    );
    _record(RangeLoadEventType.cacheHit, bytes: hit.bytes.length);
    _finished = true;
    _pump();
  }

  // Check one active seek locally when the network slots are busy. A miss
  // stays queued and cannot open a connection until a slot becomes available.
  Future<void> _probeCache() async {
    _cacheProbed = true;
    try {
      _check();
      final hit = await _readCache().timeout(owner.requestTimeout);
      _check();
      if (hit != null) _completeCacheHit(hit);
    } catch (error, stack) {
      if (error is RepresentationChanged) {
        await owner._quarantine(source.key, stack);
      }
      _fail(error, stack);
    }
  }

  Future<void> _run() async {
    _deadline = Timer(
      owner.requestTimeout,
      () => _fail(TimeoutException('Media range deadline'), StackTrace.current),
    );
    var completedBody = false;
    var received = 0;
    try {
      _check();
      final hit = await _readCache();
      _check();
      if (hit != null) {
        _completeCacheHit(hit);
        return;
      }
      source.checkRequest(owner.now());
      _record(RangeLoadEventType.requestStarted);
      final operation = owner.transport.open(source, range);
      _operation = operation;
      final response = await operation.response;
      _check();
      final info = validateRangeResponse(
        statusCode: response.statusCode,
        headers: response.headers,
        requested: range,
        expectedETag: source.expectedETag,
      );
      _setInfo(info);
      _record(RangeLoadEventType.headersReceived);
      final iterator = StreamIterator(response.body);
      _iterator = iterator;
      var first = true;
      while (true) {
        await _awaitDemand();
        if (!await iterator.moveNext()) {
          completedBody = true;
          break;
        }
        _check();
        final bytes = iterator.current;
        if (bytes.isEmpty) continue;
        _record(RangeLoadEventType.upstreamBytes, bytes: bytes.length);
        if (first) {
          first = false;
          _record(RangeLoadEventType.upstreamFirstByte);
        }
        final remaining = info.range.length - received;
        if ((!info.rangeIgnored ||
                info.range.endExclusive == info.totalLength) &&
            bytes.length > remaining) {
          throw RangeProtocolException('response_body_too_long');
        }
        final take = min(bytes.length, remaining);
        if (take > 0) {
          final chunk = (Uint8List(
            take,
          )..setRange(0, take, bytes)).asUnmodifiableView();
          _history.add(chunk);
          received += take;
          _receivedBytes = received;
          _pump();
        }
        if (info.rangeIgnored &&
            received == info.range.length &&
            info.range.endExclusive < info.totalLength) {
          // A bounded prefix of a full 200 body; never publish it at a nonzero offset.
          await iterator.cancel();
          operation.cancel();
          break;
        }
      }
      // Check cancellation/errors before validating body length: cancelling a
      // Dart StreamIterator resolves moveNext() to false rather than throwing,
      // which must be classified as RangeRequestCancelled (not truncated_body)
      // so validated prefix bytes can be persisted to SpanCache.
      _check();
      if (received != info.range.length) {
        throw RangeProtocolException('truncated_body');
      }
      _finished = true;
      owner._completedBytesByKey.update(
        source.key.digest,
        (v) => v + received,
        ifAbsent: () => received,
      );
      _deadline?.cancel();
      _pump();
      _record(RangeLoadEventType.completed, bytes: received);
      // Consumers already have bytes and stream completion. Disk writes remain
      // bounded by the active-read slots and cannot buffer an entire video.
      if (owner.cache != null && source.mayPersist) {
        try {
          final Uint8List payload;
          if (_history.length == 1) {
            payload = _history.first;
          } else {
            final builder = BytesBuilder(copy: false);
            for (final chunk in _history) {
              builder.add(chunk);
            }
            payload = builder.takeBytes();
          }
          await owner.cache!.commit(source, info, payload);
        } catch (_) {
          _record(RangeLoadEventType.cacheWriteFailed);
        }
      }
    } catch (error, stack) {
      if (error is RepresentationChanged) {
        await owner._quarantine(source.key, stack);
      }
      _fail(error, stack);
      // Persist any validated prefix bytes received before consumer/preemption
      // cancellation (e.g. ExoPlayer probing ftyp/mdat header at offset 0 on
      // moov-at-EOF MP4s before seeking to EOF) so future opens hit cache.
      final info = _info;
      if (error is RangeRequestCancelled &&
          info != null &&
          !info.rangeIgnored &&
          received > 0 &&
          received < info.range.length &&
          owner.cache != null &&
          source.mayPersist &&
          !owner._closed &&
          !owner._quarantined.contains(source.key.digest)) {
        try {
          source.checkAccess(owner.now());
          final Uint8List payload;
          if (_history.length == 1) {
            payload = _history.first;
          } else {
            final builder = BytesBuilder(copy: false);
            for (final chunk in _history) {
              builder.add(chunk);
            }
            payload = builder.takeBytes();
          }
          if (payload.length == received) {
            final prefixInfo = RangeResponseInfo(
              range: ByteRange(info.range.start, info.range.start + received),
              totalLength: info.totalLength,
              rangeIgnored: false,
              etag: info.etag,
              mimeType: info.mimeType,
            );
            await owner.cache!.commit(source, prefixInfo, payload);
          }
        } catch (_) {
          _record(RangeLoadEventType.cacheWriteFailed);
        }
      }
    } finally {
      _deadline?.cancel();
      final iterator = _iterator;
      if (iterator != null) {
        try {
          await iterator.cancel();
        } on RangeRequestCancelled {
          // Expected cancellation is already delivered through the read lease.
        }
      }
      if (!completedBody) _operation?.cancel();
      // Keep the native-connection slot until a cancelled opening request settles.
      await _operation?.settled;
      if (!_settled.isCompleted) _settled.complete();
    }
  }
}
