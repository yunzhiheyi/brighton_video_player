import 'resource.dart';

class RangeProtocolException implements Exception {
  RangeProtocolException(this.code);
  final String code;
  @override
  String toString() => 'Media range protocol: $code';
}

class RangeNotSatisfiable extends RangeProtocolException {
  RangeNotSatisfiable(this.totalLength) : super('range_not_satisfiable');
  final int? totalLength;
}

class RangeNotSupported extends RangeProtocolException {
  RangeNotSupported() : super('range_ignored_for_nonzero_offset');
}

class RepresentationChanged extends RangeProtocolException {
  RepresentationChanged() : super('representation_changed');
}

/// Validated before any response bytes are forwarded to the player.
class RangeResponseInfo {
  const RangeResponseInfo({
    required this.range,
    required this.totalLength,
    required this.rangeIgnored,
    this.etag,
    this.mimeType = 'application/octet-stream',
  });
  final ByteRange range;
  final int totalLength;
  final bool rangeIgnored;
  final String? etag;
  final String mimeType;
}

RangeResponseInfo validateRangeResponse({
  required int statusCode,
  required Map<String, String> headers,
  required ByteRange requested,
  String? expectedETag,
}) {
  final h = {
    for (final e in headers.entries) e.key.toLowerCase(): e.value.trim(),
  };
  final encoding = h['content-encoding'];
  if (encoding != null && encoding.toLowerCase() != 'identity') {
    throw RangeProtocolException('encoded_representation');
  }
  if (statusCode == 416) {
    final match = RegExp(
      r'^bytes \*/(\d+)$',
    ).firstMatch(h['content-range'] ?? '');
    throw RangeNotSatisfiable(match == null ? null : int.parse(match[1]!));
  }
  if (statusCode != 200 && statusCode != 206) {
    throw RangeProtocolException('http_$statusCode');
  }
  final etag = h['etag'];
  if (expectedETag != null && etag != expectedETag) {
    throw RepresentationChanged();
  }
  final lengthHeader = h['content-length'];
  final contentLength = lengthHeader == null
      ? null
      : int.tryParse(lengthHeader);
  if (lengthHeader != null && (contentLength == null || contentLength < 0)) {
    throw RangeProtocolException('invalid_content_length');
  }
  final mime =
      h['content-type']?.split(';').first.trim().toLowerCase() ??
      'application/octet-stream';
  if (const {
    'application/vnd.apple.mpegurl',
    'application/x-mpegurl',
    'application/dash+xml',
  }.contains(mime)) {
    throw RangeProtocolException('manifest_is_not_progressive_media');
  }
  if (mime.startsWith('text/') ||
      mime == 'application/json' ||
      mime.startsWith('multipart/')) {
    throw RangeProtocolException('non_media_response');
  }
  if (statusCode == 200) {
    // This body begins at zero, even when a nonzero Range was requested.
    if (requested.start != 0) throw RangeNotSupported();
    if (contentLength == null ||
        contentLength == 0 ||
        h.containsKey('content-range')) {
      throw RangeProtocolException('unbounded_full_response');
    }
    return RangeResponseInfo(
      range: ByteRange(
        0,
        requested.endExclusive < contentLength
            ? requested.endExclusive
            : contentLength,
      ),
      totalLength: contentLength,
      rangeIgnored: true,
      etag: etag,
      mimeType: mime,
    );
  }
  final match = RegExp(
    r'^bytes (\d+)-(\d+)/(\d+)$',
  ).firstMatch(h['content-range'] ?? '');
  if (match == null) throw RangeProtocolException('invalid_content_range');
  final start = int.parse(match[1]!);
  final last = int.parse(match[2]!);
  final total = int.parse(match[3]!);
  if (start != requested.start ||
      last < start ||
      last >= total ||
      last >= requested.endExclusive ||
      (last + 1 < requested.endExclusive && last + 1 != total)) {
    throw RangeProtocolException('range_mismatch');
  }
  final range = ByteRange(start, last + 1);
  if (contentLength != null && contentLength != range.length) {
    throw RangeProtocolException('length_header_mismatch');
  }
  return RangeResponseInfo(
    range: range,
    totalLength: total,
    rangeIgnored: false,
    etag: etag,
    mimeType: mime,
  );
}
