import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'hls_manifest_parser.dart';
import 'subtitle_parser.dart';

/// Injectable text fetcher for loading remote manifests or subtitle files.
typedef BrightonRemoteTextFetcher =
    Future<String> Function(Uri uri, {Map<String, String> headers});

const _sensitiveRedirectHeaders = {
  'authorization',
  'cookie',
  'proxy-authorization',
};

bool _sameOrigin(Uri a, Uri b) =>
    a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
    a.host.toLowerCase() == b.host.toLowerCase() &&
    a.port == b.port;

bool _isLoopbackHost(String host) {
  final lower = host.toLowerCase();
  return lower == 'localhost' ||
      lower == '127.0.0.1' ||
      lower == '::1' ||
      lower == '[::1]';
}

bool _isRedirectStatus(int code) =>
    code == 301 || code == 302 || code == 303 || code == 307 || code == 308;

/// Default zero-dependency UTF-8 HTTP(S) text fetcher backed by `dart:io`.
///
/// Uses [BytesBuilder] to avoid boxed `List<int>` overhead and follows up to
/// [maxRedirects] redirects while stripping sensitive auth headers across
/// origins. Refuses sending sensitive auth headers over non-loopback
/// cleartext `http://` unless [allowCleartextAuthHeaders] is `true`.
Future<String> fetchBrightonRemoteText(
  Uri uri, {
  Map<String, String> headers = const {},
  Duration timeout = const Duration(seconds: 8),
  int maxBytes = 4 * 1024 * 1024,
  int maxRedirects = 5,
  bool allowCleartextAuthHeaders = false,
}) async {
  if (uri.scheme != 'http' && uri.scheme != 'https') {
    throw ArgumentError('Expected an HTTP(S) URI: $uri');
  }
  if (!allowCleartextAuthHeaders &&
      uri.scheme.toLowerCase() == 'http' &&
      !_isLoopbackHost(uri.host) &&
      headers.keys.any(
        (k) => _sensitiveRedirectHeaders.contains(k.toLowerCase()),
      )) {
    throw StateError(
      'Refusing to send sensitive headers over non-loopback cleartext HTTP',
    );
  }
  final client = HttpClient()..connectionTimeout = timeout;
  try {
    var currentUri = uri;
    var activeHeaders = headers;
    var redirects = 0;

    while (true) {
      final request = await client.getUrl(currentUri).timeout(timeout);
      request.followRedirects = false;
      for (final entry in activeHeaders.entries) {
        request.headers.set(entry.key, entry.value);
      }
      final response = await request.close().timeout(timeout);
      final location = response.headers.value(HttpHeaders.locationHeader);
      if (_isRedirectStatus(response.statusCode) &&
          location != null &&
          location.isNotEmpty &&
          redirects < maxRedirects) {
        await response.drain<void>();
        final nextUri = currentUri.resolve(location);
        if (nextUri.scheme != 'http' && nextUri.scheme != 'https') {
          throw HttpException(
            'Unsupported redirect scheme: ${nextUri.scheme}',
            uri: nextUri,
          );
        }
        if (!_sameOrigin(currentUri, nextUri)) {
          activeHeaders = {
            for (final entry in activeHeaders.entries)
              if (!_sensitiveRedirectHeaders.contains(entry.key.toLowerCase()))
                entry.key: entry.value,
          };
        }
        currentUri = nextUri;
        redirects++;
        continue;
      }

      if (response.statusCode < 200 || response.statusCode >= 300) {
        await response.drain<void>();
        throw HttpException(
          'Failed to load remote media text (HTTP ${response.statusCode})',
          uri: currentUri,
        );
      }

      final builder = BytesBuilder(copy: false);
      await for (final chunk in response.timeout(timeout)) {
        builder.add(chunk);
        if (builder.length > maxBytes) {
          throw StateError('Remote media text exceeds $maxBytes byte limit');
        }
      }
      return utf8.decode(builder.takeBytes(), allowMalformed: true);
    }
  } finally {
    client.close(force: true);
  }
}

/// Fetches and parses a remote HLS Master Playlist (`.m3u8`) into selectable
/// [BrightonQualityTrack] renditions.
class BrightonHlsManifestLoader {
  const BrightonHlsManifestLoader._();

  static Future<List<BrightonQualityTrack>> load(
    Uri masterUri, {
    Map<String, String> headers = const {},
    Duration timeout = const Duration(seconds: 8),
    bool includeAutoTrack = true,
    String autoLabel = 'Auto',
    bool allowCleartextAuthHeaders = false,
    BrightonRemoteTextFetcher? fetcher,
  }) async {
    final content = fetcher != null
        ? await fetcher(masterUri, headers: headers)
        : await fetchBrightonRemoteText(
            masterUri,
            headers: headers,
            timeout: timeout,
            allowCleartextAuthHeaders: allowCleartextAuthHeaders,
          );
    return BrightonHlsManifestParser.parseMasterPlaylist(
      content,
      baseUri: masterUri,
      includeAutoTrack: includeAutoTrack,
      autoLabel: autoLabel,
    );
  }
}

/// Fetches and parses a remote WebVTT (`.vtt`) or SubRip (`.srt`) subtitle file
/// into a ready-to-render [BrightonSubtitleTrack].
class BrightonSubtitleLoader {
  const BrightonSubtitleLoader._();

  static Future<BrightonSubtitleTrack> loadFromUrl({
    required String id,
    required String label,
    required Uri uri,
    String? language,
    Map<String, String> headers = const {},
    Duration timeout = const Duration(seconds: 8),
    bool allowCleartextAuthHeaders = false,
    BrightonRemoteTextFetcher? fetcher,
  }) async {
    final content = fetcher != null
        ? await fetcher(uri, headers: headers)
        : await fetchBrightonRemoteText(
            uri,
            headers: headers,
            timeout: timeout,
            allowCleartextAuthHeaders: allowCleartextAuthHeaders,
          );
    return BrightonSubtitleTrack.parse(
      id: id,
      label: label,
      language: language,
      content: content,
    );
  }
}
