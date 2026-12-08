import 'dart:convert';

import 'package:brighton_video_player/brighton_playback_engine.dart';

const defaultNetworkDemoSamples = [
  VideoSample(
    id: 'sintel',
    title: 'Sintel trailer',
    url: 'https://media.w3.org/2010/05/sintel/trailer.mp4',
  ),
  VideoSample(
    id: 'big-buck-bunny',
    title: 'Big Buck Bunny trailer',
    url: 'https://media.w3.org/2010/05/bunny/trailer.mp4',
  ),
];

class VideoSample {
  const VideoSample({
    required this.id,
    required this.title,
    required this.url,
    this.posterUrl,
    this.posterAsset,
    this.etag,
    this.contentLength,
  });
  final String id;
  final String title;
  final String url;
  final String? posterUrl;
  final String? posterAsset;
  final String? etag;
  final int? contentLength;

  bool get isNetworkSource => _networkUri(url) != null;

  /// Demo-only public scope. Business code must supply its own authorized scope.
  MediaSource toDemoSource() => MediaSource(
    key: ResourceKey(
      tenant: 'demo',
      permissionScope: 'public-demo',
      contentId: id,
      assetVersion: etag ?? id,
      resourceKind: Uri.parse(url).path.toLowerCase().endsWith('.m3u8')
          ? 'hls'
          : 'progressive',
    ),
    uri: Uri.parse(url),
    expectedETag: etag != null && isStrongETag(etag!) ? etag : null,
  );
}

Uri? _networkUri(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      !['http', 'https'].contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  return uri;
}

/// Exact URLs, including query parameters, are preserved for signed resources.
List<VideoSample> decodeVideoSamples(String value) {
  final rows = jsonDecode(value);
  if (rows is! List) throw const FormatException('Expected a sample list');
  final ids = <String>{};
  final urls = <String>{};
  final result = <VideoSample>[];
  for (final row in rows) {
    if (row is! Map || row['url'] is! String) {
      throw const FormatException('Each sample needs a media URL');
    }
    final url = row['url'] as String;
    final size = row['contentLength'];
    if (size != null &&
        (size is! int || size <= 0 || size > 512 * 1024 * 1024)) {
      throw const FormatException('Invalid media content length');
    }
    if (_networkUri(url) == null) {
      throw const FormatException('Expected an HTTP(S) media URL');
    }
    if (!urls.add(url)) continue;
    final id = (row['id'] ?? '${result.length + 1}').toString();
    if (id.trim().isEmpty) throw const FormatException('Empty sample id');
    if (!ids.add(id)) throw const FormatException('Duplicate sample id');
    result.add(
      VideoSample(
        id: id,
        title: row['title'] is String
            ? row['title'] as String
            : 'Video ${result.length + 1}',
        url: url,
        posterUrl: row['posterUrl'] as String?,
        posterAsset: row['posterAsset'] as String?,
        etag: row['etag'] as String?,
        contentLength: size as int?,
      ),
    );
  }
  return List.unmodifiable(result);
}
