import 'dart:async';
import 'dart:io';

import 'resource.dart';

class RangeRequestCancelled implements Exception {
  RangeRequestCancelled({this.preempted = false});

  /// True when the loader aborted a lower-priority prefetch read to yield a
  /// concurrency slot to an active playback or seek read.
  final bool preempted;

  @override
  String toString() => preempted
      ? 'Media range request preempted'
      : 'Media range request cancelled';
}

class RawRangeResponse {
  const RawRangeResponse({
    required this.statusCode,
    required this.headers,
    required this.body,
  });
  final int statusCode;
  final Map<String, String> headers;
  final Stream<List<int>> body;
}

abstract class RangeTransportOperation {
  Future<RawRangeResponse> get response;

  /// Initial connection/header work has stopped, including late native results.
  Future<void> get settled;
  void cancel();
}

abstract class RangeTransport {
  RangeTransportOperation open(MediaSource source, ByteRange range);
  void close();
}

/// One client reuses connections across reads. Cancellation aborts only its own
/// request. An opening DNS/connection future may finish late; it is never reused.
///
/// Set [maxRedirects] > 0 to opt into bounded HTTP 301/302/303/307/308 redirect
/// following with automatic stripping of sensitive auth headers across origins.
class DartIoRangeTransport implements RangeTransport {
  DartIoRangeTransport({
    Duration connectionTimeout = const Duration(seconds: 12),
    this.maxRedirects = 0,
    this.allowCleartextAuthHeaders = false,
  }) : assert(maxRedirects >= 0, 'maxRedirects must be non-negative'),
       _client = HttpClient()
         ..autoUncompress = false
         ..connectionTimeout = connectionTimeout;
  final HttpClient _client;
  final int maxRedirects;
  final bool allowCleartextAuthHeaders;
  final _operations = <_IoOperation>{};
  bool _closed = false;

  @override
  RangeTransportOperation open(MediaSource source, ByteRange range) {
    if (_closed) throw StateError('Media transport is closed');
    final operation = _IoOperation(
      _client,
      source,
      range,
      maxRedirects: maxRedirects,
      allowCleartextAuthHeaders: allowCleartextAuthHeaders,
    );
    _operations.add(operation);
    unawaited(
      operation.settled.whenComplete(() => _operations.remove(operation)),
    );
    return operation;
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    for (final operation in _operations.toList()) {
      operation.cancel();
    }
    _client.close(force: true);
  }
}

class _IoOperation implements RangeTransportOperation {
  _IoOperation(
    this.client,
    this.source,
    this.range, {
    required this.maxRedirects,
    required this.allowCleartextAuthHeaders,
  }) {
    _response.future.ignore();
    unawaited(_open());
  }
  final HttpClient client;
  final MediaSource source;
  final ByteRange range;
  final int maxRedirects;
  final bool allowCleartextAuthHeaders;
  final _response = Completer<RawRangeResponse>();
  final _settled = Completer<void>();
  HttpClientRequest? _request;
  bool _cancelled = false;
  @override
  Future<RawRangeResponse> get response => _response.future;
  @override
  Future<void> get settled => _settled.future;

  static const _sensitiveHeaders = {
    'authorization',
    'cookie',
    'proxy-authorization',
  };

  static bool _isLoopbackHost(String host) {
    final lower = host.toLowerCase();
    return lower == 'localhost' ||
        lower == '127.0.0.1' ||
        lower == '::1' ||
        lower == '[::1]';
  }

  static bool _sameOrigin(Uri a, Uri b) =>
      a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
      a.host.toLowerCase() == b.host.toLowerCase() &&
      a.port == b.port;

  static bool _isRedirectStatus(int code) =>
      code == 301 || code == 302 || code == 303 || code == 307 || code == 308;

  Future<void> _open() async {
    try {
      var currentUri = source.uri;
      var activeHeaders = source.headers;
      var redirects = 0;

      if (!allowCleartextAuthHeaders &&
          currentUri.scheme.toLowerCase() == 'http' &&
          !_isLoopbackHost(currentUri.host) &&
          activeHeaders.keys.any(
            (k) => _sensitiveHeaders.contains(k.toLowerCase()),
          )) {
        throw StateError(
          'Refusing to send sensitive headers over non-loopback cleartext HTTP',
        );
      }

      while (true) {
        final request = await client.getUrl(currentUri);
        // Cancellation can precede close(), so own its private completion too.
        // The operation response/body remain the consumer-facing error paths.
        request.done.ignore();
        _request = request;
        if (_cancelled) {
          request.abort(RangeRequestCancelled());
          return;
        }
        request.followRedirects = false;
        for (final entry in activeHeaders.entries) {
          request.headers.set(entry.key, entry.value);
        }
        request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        request.headers.set(HttpHeaders.rangeHeader, range.header);
        if (source.expectedETag != null) {
          request.headers.set(HttpHeaders.ifRangeHeader, source.expectedETag!);
        }
        final result = await request.close();
        if (_cancelled) {
          request.abort(RangeRequestCancelled());
          return;
        }

        final location = result.headers.value(HttpHeaders.locationHeader);
        if (maxRedirects > 0 &&
            redirects < maxRedirects &&
            _isRedirectStatus(result.statusCode) &&
            location != null &&
            location.isNotEmpty) {
          await result.drain<void>();
          if (_cancelled) return;
          final nextUri = currentUri.resolve(location);
          if (!['http', 'https'].contains(nextUri.scheme)) {
            throw StateError('Unsupported redirect scheme: ${nextUri.scheme}');
          }
          if (!_sameOrigin(currentUri, nextUri)) {
            activeHeaders = {
              for (final entry in activeHeaders.entries)
                if (!_sensitiveHeaders.contains(entry.key.toLowerCase()))
                  entry.key: entry.value,
            };
          }
          if (!source.allowInsecureHeaders &&
              nextUri.scheme == 'http' &&
              activeHeaders.isNotEmpty) {
            activeHeaders = const {};
          }
          currentUri = nextUri;
          redirects++;
          continue;
        }

        final headers = <String, String>{};
        result.headers.forEach(
          (name, values) => headers[name] = values.join(','),
        );
        _response.complete(
          RawRangeResponse(
            statusCode: result.statusCode,
            headers: headers,
            body: result,
          ),
        );
        return;
      }
    } catch (error, stack) {
      if (!_response.isCompleted) _response.completeError(error, stack);
    } finally {
      if (!_settled.isCompleted) _settled.complete();
    }
  }

  @override
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _request?.abort(RangeRequestCancelled());
    if (!_response.isCompleted) {
      _response.completeError(RangeRequestCancelled());
    }
  }
}
