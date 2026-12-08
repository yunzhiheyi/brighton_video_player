import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'range_loader.dart';
import 'range_protocol.dart';
import 'range_transport.dart';
import 'resource.dart';
import 'span_cache.dart';

/// A finite native HTTP read, supplied as bounded upstream ranges.
/// Kept independent of sockets so parsing, streaming and cancellation are tested
/// separately from the loopback listener.
class ProgressiveRead {
  ProgressiveRead._(
    this.loader,
    this.source,
    this.info,
    this.start,
    this.end,
    this.partial,
    this._first,
    this._firstRange,
    this._firstIsCachedPrefix,
  );
  final Mp4RangeLoader loader;
  final MediaSource source;
  final RangeResponseInfo info;
  final int start;
  final int end;
  final bool partial;
  RangeReadLease? _first;
  final ByteRange _firstRange;
  final bool _firstIsCachedPrefix;
  RangeReadLease? _active;
  RangeReadLease? _lookahead;
  final _cancelSignal = Completer<void>();
  bool _cancelled = false;
  bool _listened = false;
  int get length => end - start;
  String get contentRange => 'bytes $start-${end - 1}/${info.totalLength}';

  static const _minCachedPrefixBytes = 4096;

  static const _preemptBackoffDelays = [
    Duration(milliseconds: 150),
    Duration(milliseconds: 300),
    Duration(milliseconds: 600),
    Duration(milliseconds: 1000),
  ];

  static Future<ProgressiveRead> open(
    Mp4RangeLoader loader,
    MediaSource source, {
    String? rangeHeader,
    void Function(RangeReadLease)? onLease,
    bool Function()? isCancelled,
    Future<void>? cancelSignal,
  }) async {
    final request = _HttpRange.parse(rangeHeader);
    RangeReadLease? first;
    try {
      var start = request.start ?? 0;
      // Suffix reads need the length before their start can be determined.
      // Align non-suffix chunk ends to fixed maxRangeBytes grid boundaries so
      // subsequent seeks and loops hit single cached blocks without drift.
      final firstGridEnd =
          ((start ~/ loader.maxRangeBytes) + 1) * loader.maxRangeBytes;
      var firstRange = ByteRange(
        start,
        request.suffix == null
            ? (request.end == null
                  ? firstGridEnd
                  : min(request.end!, firstGridEnd))
            : start + 1,
      );
      var firstIsCachedPrefix = false;
      if (request.suffix == null &&
          firstRange.length > _minCachedPrefixBytes &&
          loader.cache is SpanPrefixCache) {
        try {
          final prefixEnd = await (loader.cache as SpanPrefixCache)
              .cachedPrefixEnd(source, firstRange);
          if (prefixEnd != null &&
              prefixEnd < firstRange.endExclusive &&
              prefixEnd - start >= _minCachedPrefixBytes) {
            firstRange = ByteRange(start, prefixEnd);
            firstIsCachedPrefix = true;
          }
        } on MediaAccessExpired {
          rethrow;
        } on RepresentationChanged {
          rethrow;
        } catch (_) {
          // Best-effort prefix lookup; fall back to normal grid range.
        }
      }
      Future<RangeResponseInfo> openFirst(
        ByteRange targetRange,
        RangePriority activePriority,
      ) async {
        for (var attempt = 0; ; attempt++) {
          if (isCancelled?.call() == true) throw RangeRequestCancelled();
          final isActive = loader.isActiveResource(source.key);
          first = loader.read(
            source,
            targetRange,
            priority: !isActive ? RangePriority.prefetch : activePriority,
          );
          onLease?.call(first!);
          try {
            return await first!.headers;
          } on RangeRequestCancelled catch (error) {
            if (!error.preempted ||
                isCancelled?.call() == true ||
                attempt >= 40) {
              rethrow;
            }
            first?.cancel();
            first = null;
            // If this neighbor was promoted to active before the preemption
            // error unwound, retry immediately at active priority instead of
            // failing the loopback HTTP request with 502.
            if (!loader.isActiveResource(source.key)) {
              final delay =
                  _preemptBackoffDelays[min(
                    attempt,
                    _preemptBackoffDelays.length - 1,
                  )];
              await loader.waitForPrefetchTurn(
                source.key,
                minDelay: delay,
                cancelSignal: cancelSignal,
              );
            }
          }
        }
      }

      var info = await openFirst(
        firstRange,
        start == 0 ? RangePriority.playback : RangePriority.seek,
      );
      final total = info.totalLength;
      if (request.suffix != null) {
        await first!.stream.drain<void>();
        first!.cancel();
        start = max(0, total - request.suffix!);
        final suffixGridEnd =
            ((start ~/ loader.maxRangeBytes) + 1) * loader.maxRangeBytes;
        firstRange = ByteRange(start, min(total, suffixGridEnd));
        info = await openFirst(firstRange, RangePriority.seek);
      }
      final end = min(total, request.end ?? total);
      if (start >= total || end <= start) throw RangeNotSatisfiable(total);
      return ProgressiveRead._(
        loader,
        source,
        info,
        start,
        end,
        rangeHeader != null,
        first,
        firstRange,
        firstIsCachedPrefix,
      );
    } catch (_) {
      first?.cancel();
      rethrow;
    }
  }

  Stream<List<int>> get stream {
    if (_listened) throw StateError('A progressive read has one consumer');
    _listened = true;
    return _stream();
  }

  Stream<List<int>> _stream() async* {
    var offset = start;
    var consecutivePreemptions = 0;
    try {
      while (offset < end) {
        if (_cancelled) throw RangeRequestCancelled();
        source.checkAccess(loader.now());
        final gridEnd =
            ((offset ~/ loader.maxRangeBytes) + 1) * loader.maxRangeBytes;
        final range = offset == start && _first != null
            ? _firstRange
            : ByteRange(offset, min(end, gridEnd));
        final priority = !loader.isActiveResource(source.key)
            ? RangePriority.prefetch
            : (offset == start && start > 0
                  ? RangePriority.seek
                  : RangePriority.playback);
        final isCachedPrefixChunk = _first != null && _firstIsCachedPrefix;
        final lease =
            _first ??
            _lookahead ??
            loader.read(source, range, priority: priority);
        _first = null;
        _lookahead = null;
        _active = lease;
        var streamed = 0;
        try {
          final next = await lease.headers;
          if (_cancelled) throw RangeRequestCancelled();
          if (next.totalLength != info.totalLength || next.etag != info.etag) {
            throw RepresentationChanged();
          }
          final nextOffset = next.range.endExclusive;
          await for (final chunk in lease.stream) {
            if (_cancelled) throw RangeRequestCancelled();
            if (chunk.length <= _streamSliceBytes) {
              streamed += chunk.length;
              yield chunk;
            } else {
              for (var pos = 0; pos < chunk.length; pos += _streamSliceBytes) {
                if (_cancelled) throw RangeRequestCancelled();
                final sliceEnd = min(pos + _streamSliceBytes, chunk.length);
                final slice = chunk is Uint8List
                    ? Uint8List.sublistView(chunk, pos, sliceEnd)
                    : chunk.sublist(pos, sliceEnd);
                streamed += sliceEnd - pos;
                yield slice;
              }
            }
            // A paused downstream consumer must not start another request.
            // Once it accepts more data, overlap the next range with the body
            // still being read — only for the active resource so paused
            // neighbors do not monopolize shared loader concurrency slots.
            // Skip speculative lookahead while streaming a partial cached
            // header prefix or a fully cached block 0 so seek-to-midpoint
            // restores do not fire an avoidable upstream fetch for block 1
            // (1MiB..2MiB) that competes for loader slots before seeking.
            final skipBlock0CacheLookahead =
                isCachedPrefixChunk || (offset == 0 && lease.fromCache);
            if (!_cancelled &&
                !skipBlock0CacheLookahead &&
                loader.isActiveResource(source.key) &&
                streamed < next.range.length &&
                nextOffset < end &&
                _lookahead == null) {
              try {
                final lookaheadGridEnd =
                    ((nextOffset ~/ loader.maxRangeBytes) + 1) *
                    loader.maxRangeBytes;
                _lookahead = loader.read(
                  source,
                  ByteRange(nextOffset, min(end, lookaheadGridEnd)),
                  priority: RangePriority.playback,
                );
              } catch (_) {
                // The next iteration can request the range after a slot frees.
              }
            }
          }
          offset = nextOffset;
          consecutivePreemptions = 0;
        } on RangeRequestCancelled catch (error) {
          if (!error.preempted || _cancelled || consecutivePreemptions >= 40) {
            rethrow;
          }
          // A non-active neighbor chunk was preempted. Advance past
          // already-yielded bytes; if this resource has since been promoted to
          // active, resume immediately at active priority instead of aborting
          // its committed HTTP 206 stream mid-body.
          if (streamed > 0) consecutivePreemptions = 0;
          offset += streamed;
          consecutivePreemptions++;
          if (!loader.isActiveResource(source.key)) {
            final delay =
                _preemptBackoffDelays[min(
                  consecutivePreemptions - 1,
                  _preemptBackoffDelays.length - 1,
                )];
            await loader.waitForPrefetchTurn(
              source.key,
              minDelay: delay,
              cancelSignal: _cancelSignal.future,
            );
          }
          if (_cancelled) throw RangeRequestCancelled();
        } finally {
          lease.cancel();
          _active = null;
        }
      }
    } on RangeRequestCancelled {
      // Own cancellation before it crosses the async-generator cleanup
      // boundary. HttpResponse may already have cancelled its subscription,
      // so its downstream handleError is no longer an owner for this error.
      // Cancellation/preemption from another owner remains a read failure.
      if (!_cancelled) rethrow;
    } finally {
      cancel();
    }
  }

  /// Cancels any speculative lookahead read without disturbing the currently
  /// streaming HTTP response body.
  void cancelLookahead() {
    _lookahead?.cancel();
    _lookahead = null;
  }

  void cancel() {
    _cancelled = true;
    if (!_cancelSignal.isCompleted) _cancelSignal.complete();
    _first?.cancel();
    _active?.cancel();
    _lookahead?.cancel();
    _first = null;
    _lookahead = null;
  }
}

class _HttpRange {
  _HttpRange({this.start, this.end, this.suffix});
  final int? start;
  final int? end;
  final int? suffix;
  static _HttpRange parse(String? value) {
    if (value == null) return _HttpRange(start: 0);
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(value.trim());
    if (match == null) throw RangeNotSatisfiable(null);
    final a = int.tryParse(match[1]!);
    final b = int.tryParse(match[2]!);
    if (match[1]!.isEmpty) {
      if (b == null || b <= 0) throw RangeNotSatisfiable(null);
      return _HttpRange(suffix: b);
    }
    if (a == null) throw RangeNotSatisfiable(null);
    if (match[2]!.isNotEmpty && (b == null || b < a || b + 1 <= b)) {
      throw RangeNotSatisfiable(null);
    }
    return _HttpRange(start: a, end: b == null ? null : b + 1);
  }
}

const int _streamSliceBytes = 64 * 1024;

/// An opt-in MP4-only gateway; never accepts an origin URL from HTTP input.
/// It does not own the loader. Close the gateway before closing its loader.
class Mp4LoopbackProxy {
  Mp4LoopbackProxy(
    this.loader, {
    this.maxRoutes = 16,
    this.maxRequests = 16,
    this.routeIdleTtl = const Duration(minutes: 30),
  }) {
    if (maxRoutes <= 0 || maxRequests <= 0) {
      throw ArgumentError('Invalid proxy budget');
    }
  }
  final Mp4RangeLoader loader;
  final int maxRoutes;
  final int maxRequests;
  final Duration routeIdleTtl;
  final _routes = <String, _ProxyRoute>{};
  final _tasks = <Future<void>>{};
  final _random = Random.secure();
  HttpServer? _server;
  int? _port;
  Future<HttpServer>? _opening;
  bool _closed = false;
  int _active = 0;

  Future<HttpServer> _start() => _opening ??= _bind();
  Future<HttpServer> _bind() async {
    late final HttpServer server;
    try {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, _port ?? 0);
    } catch (_) {
      _opening = null;
      rethrow;
    }
    if (_closed) {
      await server.close(force: true);
      throw StateError('Proxy closed');
    }
    _server = server;
    _port = server.port;
    server.listen(
      (request) {
        late final Future<void> task;
        task = _serve(request).whenComplete(() => _tasks.remove(task));
        _tasks.add(task);
      },
      onDone: () {
        if (identical(_server, server)) {
          _server = null;
          _opening = null;
        }
      },
    );
    return server;
  }

  Future<bool> recoverIfNeeded() async {
    if (_closed) throw StateError('Proxy closed');
    if (_server != null) return false;
    await _start();
    return true;
  }

  Future<Uri> register(MediaSource source) async {
    if (_closed) throw StateError('Proxy closed');
    if (source.key.resourceKind != 'progressive') {
      throw UnsupportedError(
        'The range gateway only accepts progressive media',
      );
    }
    source.checkAccess(loader.now());
    final server = await _start();
    if (_closed) throw StateError('Proxy closed');
    if (_routes.length >= maxRoutes) {
      final now = loader.now();
      _routes.removeWhere((_, route) {
        if (route.cancellations.isNotEmpty) return false;
        final expiresAt = route.source.accessExpiresAt;
        final accessExpired = expiresAt != null && !now.isBefore(expiresAt);
        final idleExpired = now.difference(route.lastActiveAt) >= routeIdleTtl;
        return accessExpired || idleExpired;
      });
    }
    if (_routes.length >= maxRoutes) {
      throw StateError('Proxy route budget exhausted');
    }
    final token = List.generate(
      24,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final fileName = _progressiveProxyFileName(source.uri);
    _routes[token] = _ProxyRoute(source, fileName, loader.now());
    return Uri.parse('http://127.0.0.1:${server.port}/$token/$fileName');
  }

  void revoke(Uri uri) {
    if (uri.pathSegments.isEmpty) return;
    final route = _routes.remove(uri.pathSegments.first);
    if (route == null) return;
    route.revoked = true;
    for (final cancel in route.cancellations.toList()) {
      cancel();
    }
  }

  /// Returns true when [key] currently has a live, non-revoked loopback HTTP
  /// request in progress (including while waiting in loader queue/backoff).
  bool hasActiveRequest(ResourceKey key) => _routes.values.any(
    (route) =>
        !route.revoked &&
        route.source.key == key &&
        route.cancellations.isNotEmpty,
  );

  /// Immediately cancels speculative lookahead reads on all non-active routes
  /// so the newly active resource gets loader concurrency slots right away
  /// without closing paused neighbors' open HTTP streams.
  void setActiveResource(ResourceKey? key) {
    if (key == null) return;
    for (final route in _routes.values) {
      if (route.source.key != key) {
        for (final cancelLookahead in route.lookaheadCancellations.toList()) {
          cancelLookahead();
        }
      }
    }
  }

  bool _evictNonActiveRequest(ResourceKey activeKey) {
    for (final other in _routes.values) {
      if (other.source.key != activeKey && other.cancellations.isNotEmpty) {
        other.cancellations.first();
        return true;
      }
    }
    return false;
  }

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    // Disable HTTP/1.1 keep-alive on loopback range streams so native HTTP
    // clients (Android HttpURLConnection / OkHttp) close aborted seek sockets
    // immediately instead of draining megabytes of unread cached data or
    // reusing half-closed loopback connections across rapid seeks and loops.
    response.persistentConnection = false;
    final parts = request.uri.pathSegments;
    final candidate = parts.length == 2 ? _routes[parts.first] : null;
    final route = candidate != null && parts.last == candidate.fileName
        ? candidate
        : null;
    if (route == null || route.revoked) {
      response.statusCode = 404;
      await response.close();
      return;
    }
    route.lastActiveAt = loader.now();
    if (request.method != 'GET' && request.method != 'HEAD') {
      response.statusCode = 405;
      response.headers.set('allow', 'GET, HEAD');
      await response.close();
      return;
    }
    if (_active >= maxRequests && loader.isActiveResource(route.source.key)) {
      _evictNonActiveRequest(route.source.key);
    }
    if (_active >= maxRequests) {
      response.statusCode = 503;
      await response.close();
      return;
    }
    _active++;
    var slotReleased = false;
    void releaseSlot() {
      if (slotReleased) return;
      slotReleased = true;
      _active--;
    }

    ProgressiveRead? read;
    RangeReadLease? opening;
    final openCancelSignal = Completer<void>();
    var committed = false;
    var disconnected = false;
    late final void Function() cancel;
    cancel = () {
      disconnected = true;
      if (!openCancelSignal.isCompleted) openCancelSignal.complete();
      route.cancellations.remove(cancel);
      releaseSlot();
      opening?.cancel();
      read?.cancel();
    };

    route.cancellations.add(cancel);
    unawaited(
      response.done.then<void>(
        (_) => cancel(),
        onError: (Object _) => cancel(),
      ),
    );
    try {
      route.source.checkAccess(loader.now());
      read = await ProgressiveRead.open(
        loader,
        route.source,
        rangeHeader: request.headers.value(HttpHeaders.rangeHeader),
        onLease: (lease) {
          opening = lease;
          if (disconnected || route.revoked) lease.cancel();
        },
        isCancelled: () => disconnected || route.revoked,
        cancelSignal: openCancelSignal.future,
      );
      if (disconnected || route.revoked) throw RangeRequestCancelled();
      route.lookaheadCancellations.add(read.cancelLookahead);
      response.statusCode = read.partial ? 206 : 200;
      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.contentTypeHeader, read.info.mimeType);
      response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      if (read.partial) {
        response.headers.set(HttpHeaders.contentRangeHeader, read.contentRange);
      }
      if (read.info.etag != null) {
        response.headers.set(HttpHeaders.etagHeader, read.info.etag!);
      }
      response.contentLength = read.length;
      // Conditional requests are not silently served against a different version.
      final validator = request.headers.value(HttpHeaders.ifRangeHeader);
      if (validator != null && validator != read.info.etag) {
        response.statusCode = 412;
        response.contentLength = 0;
        response.headers.removeAll(HttpHeaders.contentRangeHeader);
      } else if (request.method == 'GET') {
        response.bufferOutput = false;
        committed = true;
        await response.addStream(
          read.stream.handleError((Object error, StackTrace stack) {
            if (!disconnected && !route.revoked) {
              Error.throwWithStackTrace(error, stack);
            }
          }, test: (error) => error is RangeRequestCancelled),
        );
      }
      await response.close();
    } catch (error) {
      if (!committed && !disconnected) {
        response.contentLength = 0;
        response.statusCode = switch (error) {
          RangeNotSatisfiable() => 416,
          MediaAccessExpired() => 403,
          MediaRequestExpired() => 403,
          _ => 502,
        };
        if (error is RangeNotSatisfiable && error.totalLength != null) {
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes */${error.totalLength}',
          );
        }
      }
      try {
        await response.close();
      } catch (_) {}
    } finally {
      cancel();
      if (read != null) {
        route.lookaheadCancellations.remove(read.cancelLookahead);
      }
      route.cancellations.remove(cancel);
      releaseSlot();
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    for (final route in _routes.values) {
      route.revoked = true;
      for (final cancel in route.cancellations.toList()) {
        cancel();
      }
    }
    _routes.clear();
    await _server?.close(force: true);
    await Future.wait(_tasks.toList());
  }
}

String _progressiveProxyFileName(Uri uri) {
  final lower = uri.path.toLowerCase();
  if (lower.endsWith('.mov') || lower.endsWith('.qt')) return 'media.mov';
  if (lower.endsWith('.m4v')) return 'media.m4v';
  if (lower.endsWith('.webm')) return 'media.webm';
  if (lower.endsWith('.mkv')) return 'media.mkv';
  return 'media.mp4';
}

class _ProxyRoute {
  _ProxyRoute(this.source, this.fileName, this.lastActiveAt);
  final MediaSource source;
  final String fileName;
  DateTime lastActiveAt;
  bool revoked = false;
  final cancellations = <void Function()>{};
  final lookaheadCancellations = <void Function()>{};
}
