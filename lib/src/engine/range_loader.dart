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
      }
    } catch (error, stack) {
      _fail(error, stack);
      _release();
    }
  }

  void _fail(Object error, StackTrace stack) {
    if (_ended) return;
    _ended = true;
    if (!_headers.isCompleted) _headers.completeError(error, stack);
    if (!_done.isCompleted) _done.completeError(error, stack);
    _controller.addError(error, stack);
    unawaited(_controller.close());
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
    DateTime Function()? now,
  }) : now = now ?? DateTime.now {
    if (maxConcurrent <= 0 ||
        maxQueued <= 0 ||
        maxLeases <= 0 ||
        maxRangeBytes <= 0 ||
        requestTimeout <= Duration.zero) {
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
  final DateTime Function() now;
  final _clock = Stopwatch()..start();
  final _events = StreamController<RangeLoadEvent>.broadcast();
  final _inflight = <String, _SharedRead>{};
  final _queue = <_SharedRead>[];
  final _leases = <RangeReadLease>{};
  final _representations = <String, RangeResponseInfo>{};
  final _quarantined = <String>{};
  final _tasks = <Future<void>>{};
  int _active = 0;
  int _sequence = 0;
  bool _closed = false;
  Stream<RangeLoadEvent> get events => _events.stream;
  int get activeReads => _active;
  int get queuedReads => _queue.length;
  int get activeLeases => _leases.length;

  void cancelResource(ResourceKey key) {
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
        priority.index,
        _sequence++,
      );
      _inflight[id] = shared;
      _queue.add(shared);
      shared._record(RangeLoadEventType.queued);
    } else {
      shared.priority = min(shared.priority, priority.index);
    }
    final lease = RangeReadLease._(shared, source, startedRequest);
    shared._leases.add(lease);
    _leases.add(lease);
    if (shared._info != null) lease._setInfo(shared._info!);
    if (priority == RangePriority.seek && _active >= maxConcurrent) {
      for (final candidate in _inflight.values.toList()) {
        if (candidate.priority == RangePriority.prefetch.index &&
            !candidate._finished &&
            !_queue.contains(candidate)) {
          candidate._abort();
          break;
        }
      }
    }
    scheduleMicrotask(_schedule);
    return lease;
  }

  void _schedule() {
    if (_closed) return;
    _queue.sort(
      (a, b) => a.priority == b.priority
          ? a.sequence.compareTo(b.sequence)
          : a.priority.compareTo(b.priority),
    );
    while (_active < maxConcurrent && _queue.isNotEmpty) {
      final read = _queue.removeAt(0);
      if (read._leases.isEmpty) {
        _remove(read);
        continue;
      }
      _active++;
      late final Future<void> task;
      task = read._run().whenComplete(() {
        _active--;
        _remove(read);
        _tasks.remove(task);
        _schedule();
      });
      _tasks.add(task);
    }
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

  Future<void> _quarantine(ResourceKey key, StackTrace stack) async {
    _quarantined.add(key.digest);
    // Fail other ranges immediately; disk invalidation must not leave them
    // streaming bytes from a representation that can no longer be stitched.
    for (final read in _inflight.values.toList()) {
      if (read.source.key == key) {
        read._fail(RepresentationChanged(), stack);
      }
    }
    try {
      await cache?.invalidate(key);
    } catch (_) {
      // The in-memory quarantine still prevents further reads in this loader.
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final lease in _leases.toList()) {
      lease.cancel();
    }
    _queue.clear();
    transport.close();
    await Future.wait(_tasks.toList());
    await _events.close();
  }
}

class _SharedRead {
  _SharedRead(
    this.owner,
    this.id,
    this.source,
    this.range,
    this.priority,
    this.sequence,
  );
  final Mp4RangeLoader owner;
  final String id;
  final MediaSource source;
  final ByteRange range;
  int priority;
  final int sequence;
  final _leases = <RangeReadLease>{};
  final _settled = Completer<void>();
  final _history = <Uint8List>[];
  RangeResponseInfo? _info;
  RangeTransportOperation? _operation;
  StreamIterator<List<int>>? _iterator;
  Completer<void>? _demand;
  bool _finished = false;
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

  void _abort() {
    _fail(RangeRequestCancelled(), StackTrace.current);
    if (owner._queue.contains(this)) {
      owner._remove(this);
      if (!_settled.isCompleted) _settled.complete();
    }
  }

  Future<void> _run() async {
    _deadline = Timer(
      owner.requestTimeout,
      () => _fail(TimeoutException('Media range deadline'), StackTrace.current),
    );
    var completedBody = false;
    try {
      _check();
      CachedRange? hit;
      try {
        hit = await owner.cache?.read(source, range);
      } on MediaAccessExpired {
        rethrow;
      } on RepresentationChanged {
        rethrow;
      } catch (_) {
        _record(RangeLoadEventType.cacheReadFailed);
      }
      _check();
      if (hit != null) {
        _setInfo(hit.info);
        _history.add(hit.bytes);
        _record(RangeLoadEventType.cacheHit, bytes: hit.bytes.length);
        _finished = true;
        _pump();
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
      var received = 0;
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
      if (received != info.range.length) {
        throw RangeProtocolException('truncated_body');
      }
      _check();
      _finished = true;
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
