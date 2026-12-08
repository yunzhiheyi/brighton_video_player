import 'package:video_player/video_player.dart';

/// Supported media container and streaming formats for [BrightonVideoController].
///
/// Use [BrightonMediaFormat.auto] (default) to infer the format from the source
/// URL path extension, or pass an explicit value when playing extension-less
/// signed URLs (e.g. tokenized HLS `.m3u8` or DASH `.mpd` endpoints).
enum BrightonMediaFormat { auto, mp4, mov, m4v, hls, dash, webm, mkv, other }

extension BrightonMediaFormatCapabilities on BrightonMediaFormat {
  /// True for manifest-based adaptive streaming protocols (HLS, DASH).
  bool get isAdaptiveStream =>
      this == BrightonMediaFormat.hls || this == BrightonMediaFormat.dash;

  /// True for single-file progressive container formats (MP4, MOV, etc.).
  bool get isProgressive => !isAdaptiveStream;

  /// Whether this format is eligible for the single-file HTTP Range proxy and
  /// L1 head-byte prefetcher. Adaptive manifests must bypass the single-file
  /// Range proxy and route directly to the native streaming stack.
  bool get supportsRangeProxy => isProgressive;

  /// Platform [VideoFormat] hint forwarded to `video_player` for network URIs.
  VideoFormat? get videoFormatHint => switch (this) {
    BrightonMediaFormat.hls => VideoFormat.hls,
    BrightonMediaFormat.dash => VideoFormat.dash,
    _ => null,
  };

  /// Default MIME type associated with this format.
  String get defaultMimeType => switch (this) {
    BrightonMediaFormat.mp4 || BrightonMediaFormat.m4v => 'video/mp4',
    BrightonMediaFormat.mov => 'video/quicktime',
    BrightonMediaFormat.hls => 'application/vnd.apple.mpegurl',
    BrightonMediaFormat.dash => 'application/dash+xml',
    BrightonMediaFormat.webm => 'video/webm',
    BrightonMediaFormat.mkv => 'video/x-matroska',
    BrightonMediaFormat.auto ||
    BrightonMediaFormat.other => 'application/octet-stream',
  };

  /// Short uppercase label suitable for developer diagnostics HUDs.
  String get label => switch (this) {
    BrightonMediaFormat.mp4 => 'MP4',
    BrightonMediaFormat.mov => 'MOV',
    BrightonMediaFormat.m4v => 'M4V',
    BrightonMediaFormat.hls => 'HLS',
    BrightonMediaFormat.dash => 'DASH',
    BrightonMediaFormat.webm => 'WEBM',
    BrightonMediaFormat.mkv => 'MKV',
    BrightonMediaFormat.auto || BrightonMediaFormat.other => 'MEDIA',
  };
}

/// Resolves the effective [BrightonMediaFormat] from an explicit [declared]
/// hint or by inspecting the normalized path extension of [sourceUrl].
BrightonMediaFormat resolveMediaFormat(
  String sourceUrl, {
  BrightonMediaFormat declared = BrightonMediaFormat.auto,
}) {
  if (declared != BrightonMediaFormat.auto) return declared;
  final uri = Uri.tryParse(sourceUrl.trim());
  final path = (uri != null && uri.path.isNotEmpty ? uri.path : sourceUrl)
      .toLowerCase();
  if (path.endsWith('.m3u8') || path.endsWith('.m3u')) {
    return BrightonMediaFormat.hls;
  }
  if (path.endsWith('.mpd')) return BrightonMediaFormat.dash;
  if (path.endsWith('.mov') || path.endsWith('.qt')) {
    return BrightonMediaFormat.mov;
  }
  if (path.endsWith('.m4v')) return BrightonMediaFormat.m4v;
  if (path.endsWith('.mp4')) return BrightonMediaFormat.mp4;
  if (path.endsWith('.webm')) return BrightonMediaFormat.webm;
  if (path.endsWith('.mkv')) return BrightonMediaFormat.mkv;
  return BrightonMediaFormat.other;
}
