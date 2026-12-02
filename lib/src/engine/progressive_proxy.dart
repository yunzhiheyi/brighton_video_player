import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'range_loader.dart';
import 'range_protocol.dart';
import 'range_transport.dart';
import 'resource.dart';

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
  );
  final Mp4RangeLoader loader;
  final MediaSource source;
  final RangeResponseInfo info;
  final int start;
  final int end;
  final bool partial;
  RangeReadLease? _first;
  final ByteRange _firstRange;
  RangeReadLease? _active;
  bool _cancelled = false;
  bool _listened = false;
  int get length => end - start;
  String get contentRange => 'bytes $start-${end - 1}/${info.totalLength}';

  static Future<ProgressiveRead> open(
    Mp4RangeLoader loader,
    MediaSource source, {
    String? rangeHeader,
    void Function(RangeReadLease)? onLease,
  }) async {
    final request = _HttpRange.parse(rangeHeader);
    RangeReadLease? first;
    try {
      var start = request.start ?? 0;
      // Suffix reads need the length before their start can be determined.
      var firstRange = ByteRange(
        start,
        start +
            (request.suffix == null
                ? min(
                    loader.maxRangeBytes,
                    request.end == null
                        ? loader.maxRangeBytes
                        : request.end! - start,
                  )
                : 1),
      );
      first = loader.read(
        source,
        firstRange,
        priority: start == 0 ? RangePriority.playback : RangePriority.seek,
      );
      onLease?.call(first);
      var info = await first.headers;
      final total = info.totalLength;
      if (request.suffix != null) {
        await first.stream.drain<void>();
        first.cancel();
        start = max(0, total - request.suffix!);
        firstRange = ByteRange(start, min(total, start + loader.maxRangeBytes));
        first = loader.read(source, firstRange, priority: RangePriority.seek);
        onLease?.call(first);
        info = await first.headers;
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
    try {
      while (offset < end) {
        if (_cancelled) throw RangeRequestCancelled();
        source.checkAccess(loader.now());
        final range = offset == start
            ? _firstRange
            : ByteRange(offset, min(end, offset + loader.maxRangeBytes));
        final lease =
            _first ??
            loader.read(
              source,
              range,
              priority: offset == start && start > 0
                  ? RangePriority.seek
                  : RangePriority.playback,
            );
        _first = null;
        _active = lease;
        try {
          final next = await lease.headers;
          if (_cancelled) throw RangeRequestCancelled();
          if (next.totalLength != info.totalLength || next.etag != info.etag) {
            throw RepresentationChanged();
          }
          await for (final chunk in lease.stream) {
            if (_cancelled) throw RangeRequestCancelled();
            yield chunk;
          }
          offset = next.range.endExclusive;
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

  void cancel() {
    _cancelled = true;
    _first?.cancel();
    _active?.cancel();
    _first = null;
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

/// An opt-in MP4-only gateway; never accepts an origin URL from HTTP input.
/// It does not own the loader. Close the gateway before closing its loader.
class Mp4LoopbackProxy {
  Mp4LoopbackProxy(this.loader, {this.maxRoutes = 16, this.maxRequests = 4}) {
    if (maxRoutes <= 0 || maxRequests <= 0) {
      throw ArgumentError('Invalid proxy budget');
    }
  }
  final Mp4RangeLoader loader;
  final int maxRoutes;
  final int maxRequests;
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
        final expiresAt = route.source.accessExpiresAt;
        return expiresAt != null &&
            !now.isBefore(expiresAt) &&
            route.cancellations.isEmpty;
      });
    }
    if (_routes.length >= maxRoutes) {
      throw StateError('Proxy route budget exhausted');
    }
    final token = List.generate(
      24,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    _routes[token] = _ProxyRoute(source);
    return Uri.parse('http://127.0.0.1:${server.port}/$token/media.mp4');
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

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    final parts = request.uri.pathSegments;
    final route = parts.length == 2 && parts.last == 'media.mp4'
        ? _routes[parts.first]
        : null;
    if (route == null || route.revoked) {
      response.statusCode = 404;
      await response.close();
      return;
    }
    if (request.method != 'GET' && request.method != 'HEAD') {
      response.statusCode = 405;
      response.headers.set('allow', 'GET, HEAD');
      await response.close();
      return;
    }
    if (_active >= maxRequests) {
      response.statusCode = 503;
      await response.close();
      return;
    }
    _active++;
    ProgressiveRead? read;
    RangeReadLease? opening;
    var committed = false;
    var disconnected = false;
    void cancel() {
      disconnected = true;
      opening?.cancel();
      read?.cancel();
    }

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
      );
      if (disconnected || route.revoked) throw RangeRequestCancelled();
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
      route.cancellations.remove(cancel);
      _active--;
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

class _ProxyRoute {
  _ProxyRoute(this.source);
  final MediaSource source;
  bool revoked = false;
  final cancellations = <void Function()>{};
}
