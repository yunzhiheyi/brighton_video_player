import 'dart:async';
import 'dart:io';

import 'resource.dart';

class RangeRequestCancelled implements Exception {
  @override
  String toString() => 'Media range request cancelled';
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
class DartIoRangeTransport implements RangeTransport {
  DartIoRangeTransport({
    Duration connectionTimeout = const Duration(seconds: 12),
  }) : _client = HttpClient()
         ..autoUncompress = false
         ..connectionTimeout = connectionTimeout;
  final HttpClient _client;
  final _operations = <_IoOperation>{};
  bool _closed = false;

  @override
  RangeTransportOperation open(MediaSource source, ByteRange range) {
    if (_closed) throw StateError('Media transport is closed');
    final operation = _IoOperation(_client, source, range);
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
  _IoOperation(this.client, this.source, this.range) {
    _response.future.ignore();
    unawaited(_open());
  }
  final HttpClient client;
  final MediaSource source;
  final ByteRange range;
  final _response = Completer<RawRangeResponse>();
  final _settled = Completer<void>();
  HttpClientRequest? _request;
  bool _cancelled = false;
  @override
  Future<RawRangeResponse> get response => _response.future;
  @override
  Future<void> get settled => _settled.future;

  Future<void> _open() async {
    try {
      final request = await client.getUrl(source.uri);
      // Cancellation can precede close(), so own its private completion too.
      // The operation response/body remain the consumer-facing error paths.
      request.done.ignore();
      _request = request;
      if (_cancelled) {
        request.abort(RangeRequestCancelled());
        return;
      }
      request.followRedirects = false;
      for (final entry in source.headers.entries) {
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
