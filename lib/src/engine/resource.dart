import 'dart:convert';

import 'package:crypto/crypto.dart';

/// A complete byte representation, independent of URLs, credentials and ranges.
class ResourceKey {
  ResourceKey({
    required this.tenant,
    required this.permissionScope,
    required this.contentId,
    required this.assetVersion,
    this.rendition = 'original',
    this.resourceKind = 'progressive',
    this.transform = '',
  }) {
    for (final value in [
      tenant,
      permissionScope,
      contentId,
      assetVersion,
      rendition,
      resourceKind,
    ]) {
      if (value.trim().isEmpty) {
        throw ArgumentError('Resource identity must not be empty');
      }
    }
  }

  final String tenant;
  final String permissionScope;
  final String contentId;
  final String assetVersion;
  final String rendition;
  final String resourceKind;
  final String transform;

  late final String canonical = jsonEncode([
    tenant,
    permissionScope,
    contentId,
    assetVersion,
    rendition,
    resourceKind,
    transform,
  ]);
  late final String digest = sha256.convert(utf8.encode(canonical)).toString();

  @override
  bool operator ==(Object other) =>
      other is ResourceKey && canonical == other.canonical;
  @override
  int get hashCode => canonical.hashCode;
}

/// Half-open byte interval [start, endExclusive).
class ByteRange {
  ByteRange(this.start, this.endExclusive) {
    if (start < 0 || endExclusive <= start) {
      throw ArgumentError('Invalid byte range');
    }
  }
  final int start;
  final int endExclusive;
  int get length => endExclusive - start;
  String get header => 'bytes=$start-${endExclusive - 1}';
  bool contains(ByteRange other) =>
      start <= other.start && endExclusive >= other.endExclusive;
  bool overlaps(ByteRange other) =>
      start < other.endExclusive && other.start < endExclusive;

  @override
  bool operator ==(Object other) =>
      other is ByteRange &&
      start == other.start &&
      endExclusive == other.endExclusive;
  @override
  int get hashCode => Object.hash(start, endExclusive);
}

class CacheSpan {
  const CacheSpan({required this.resource, required this.range});
  final ResourceKey resource;
  final ByteRange range;
}

class MediaAccessExpired implements Exception {
  @override
  String toString() => 'Media access has expired';
}

class MediaRequestExpired implements Exception {
  @override
  String toString() => 'Media request URL has expired';
}

/// Supplied by an authorized resolver. It does not infer permission from a URL.
/// URL signature expiry and permission expiry have deliberately separate clocks.
class MediaSource {
  MediaSource({
    required this.key,
    required this.uri,
    Map<String, String> headers = const {},
    this.expectedETag,
    this.immutableVersion = false,
    this.requestExpiresAt,
    this.accessExpiresAt,
    this.allowInsecureHeaders = true,
  }) : headers = Map.unmodifiable(_normalizeHeaders(headers)) {
    if (!['https', 'http'].contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      throw ArgumentError('Expected an HTTP(S) media URL without user info');
    }
    if (!allowInsecureHeaders &&
        uri.scheme == 'http' &&
        this.headers.isNotEmpty) {
      throw ArgumentError('Headers require HTTPS under this media policy');
    }
    if (expectedETag != null && !isStrongETag(expectedETag!)) {
      throw ArgumentError('Expected a quoted strong ETag');
    }
  }

  final ResourceKey key;

  /// False rejects every host-supplied header on cleartext HTTP. Defaults to
  /// true for compatibility with existing internal/local HTTP integrations.
  final bool allowInsecureHeaders;
  final Uri uri;
  final Map<String, String> headers;
  final String? expectedETag;
  final bool immutableVersion;
  final DateTime? requestExpiresAt;
  final DateTime? accessExpiresAt;
  bool get mayPersist => immutableVersion || expectedETag != null;

  void checkAccess(DateTime now) {
    if (accessExpiresAt != null && !now.isBefore(accessExpiresAt!)) {
      throw MediaAccessExpired();
    }
  }

  void checkRequest(DateTime now) {
    checkAccess(now);
    if (requestExpiresAt != null && !now.isBefore(requestExpiresAt!)) {
      throw MediaRequestExpired();
    }
  }

  /// Used only to isolate in-flight network requests, never as a resource key.
  /// Signed query parameters and credential differences are not discarded.
  late final String requestFingerprint = _fingerprint();
  String _fingerprint() {
    final names = headers.keys.toList()..sort();
    return sha256
        .convert(
          utf8.encode(
            jsonEncode([
              key.canonical,
              uri.toString(),
              expectedETag,
              for (final name in names) [name, headers[name]],
            ]),
          ),
        )
        .toString();
  }
}

bool isStrongETag(String value) =>
    RegExp(r'^"[\x21\x23-\x7e\x80-\xff]*"$').hasMatch(value);

Map<String, String> _normalizeHeaders(Map<String, String> headers) {
  final result = <String, String>{};
  for (final entry in headers.entries) {
    final name = entry.key.trim().toLowerCase();
    if (!RegExp(r"^[!#$%&'*+.^_`|~0-9a-z-]+$").hasMatch(name) ||
        entry.value.contains('\r') ||
        entry.value.contains('\n') ||
        result.containsKey(name)) {
      throw ArgumentError('Invalid or duplicate HTTP header');
    }
    if (const {
      'range',
      'if-range',
      'accept-encoding',
      'content-length',
      'host',
      'connection',
      'transfer-encoding',
    }.contains(name)) {
      throw ArgumentError('Header is controlled by the media transport: $name');
    }
    result[name] = entry.value;
  }
  return result;
}
