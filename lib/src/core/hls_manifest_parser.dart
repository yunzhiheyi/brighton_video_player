/// Playable video quality / bitrate rendition descriptor, suitable for HLS
/// master-playlist variants or multi-URL progressive ladders.
class BrightonQualityTrack {
  const BrightonQualityTrack({
    required this.id,
    required this.label,
    required this.uri,
    this.nativeTrackId,
    this.bandwidth,
    this.width,
    this.height,
    this.codecs,
    this.frameRate,
    this.isAuto = false,
  });

  final String id;
  final String label;
  final Uri uri;
  final String? nativeTrackId;
  final int? bandwidth;
  final int? width;
  final int? height;
  final String? codecs;
  final double? frameRate;
  final bool isAuto;
}

/// Selectable native audio track reported by ExoPlayer / AVFoundation.
class BrightonAudioTrack {
  const BrightonAudioTrack({
    required this.id,
    this.label,
    this.language,
    this.isSelected = false,
    this.bitrate,
    this.sampleRate,
    this.channelCount,
    this.codec,
  });

  final String id;
  final String? label;
  final String? language;
  final bool isSelected;
  final int? bitrate;
  final int? sampleRate;
  final int? channelCount;
  final String? codec;

  /// Human-readable label preferring [label], then uppercased [language],
  /// then [id], or [fallback] if all are empty.
  String displayLabel({String fallback = 'Default'}) {
    final trimmed = label?.trim();
    if (trimmed != null && trimmed.isNotEmpty) return trimmed;
    final lang = language?.trim();
    if (lang != null && lang.isNotEmpty) return lang.toUpperCase();
    return id.isNotEmpty ? id : fallback;
  }
}

/// Pure-Dart RFC 8216 HLS Master Playlist (`#EXT-X-STREAM-INF`) parser that
/// extracts selectable [BrightonQualityTrack] renditions for quality switching.
class BrightonHlsManifestParser {
  const BrightonHlsManifestParser._();

  static final RegExp _attrPattern = RegExp(r'([A-Z0-9-]+)=("[^"]*"|[^,]*)');

  /// Parses an HLS master playlist string [content] relative to [baseUri].
  ///
  /// Returns an empty list if [content] is a media playlist (no
  /// `#EXT-X-STREAM-INF` entries) rather than a master playlist.
  static List<BrightonQualityTrack> parseMasterPlaylist(
    String content, {
    required Uri baseUri,
    bool includeAutoTrack = true,
    String autoLabel = 'Auto',
  }) {
    final lines = content
        .split(RegExp(r'\r?\n'))
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();

    final variants = <BrightonQualityTrack>[];
    Map<String, String>? pendingAttrs;

    for (final line in lines) {
      if (line.startsWith('#EXT-X-STREAM-INF:')) {
        final rawAttrs = line.substring('#EXT-X-STREAM-INF:'.length);
        pendingAttrs = _parseAttributes(rawAttrs);
        continue;
      }
      if (line.startsWith('#')) continue;
      if (pendingAttrs != null) {
        final attrs = pendingAttrs;
        pendingAttrs = null;

        final bandwidth =
            int.tryParse(attrs['AVERAGE-BANDWIDTH'] ?? '') ??
            int.tryParse(attrs['BANDWIDTH'] ?? '');
        int? width;
        int? height;
        final res = attrs['RESOLUTION'];
        if (res != null && res.contains('x')) {
          final parts = res.split('x');
          if (parts.length == 2) {
            width = int.tryParse(parts[0]);
            height = int.tryParse(parts[1]);
          }
        }
        final frameRate = double.tryParse(attrs['FRAME-RATE'] ?? '');
        final codecs = attrs['CODECS'];
        final uri = baseUri.resolve(line);
        final label = _formatLabel(height: height, bandwidth: bandwidth);

        variants.add(
          BrightonQualityTrack(
            id: '${height ?? 0}_${bandwidth ?? variants.length}',
            label: label,
            uri: uri,
            bandwidth: bandwidth,
            width: width,
            height: height,
            codecs: codecs,
            frameRate: frameRate,
          ),
        );
      }
    }

    if (variants.isEmpty) return const [];

    variants.sort((a, b) {
      final hCmp = (b.height ?? 0).compareTo(a.height ?? 0);
      if (hCmp != 0) return hCmp;
      return (b.bandwidth ?? 0).compareTo(a.bandwidth ?? 0);
    });

    if (!includeAutoTrack) return List.unmodifiable(variants);
    return List.unmodifiable([
      BrightonQualityTrack(
        id: 'auto',
        label: autoLabel,
        uri: baseUri,
        isAuto: true,
      ),
      ...variants,
    ]);
  }

  static Map<String, String> _parseAttributes(String raw) {
    final result = <String, String>{};
    for (final match in _attrPattern.allMatches(raw)) {
      final key = match.group(1);
      var value = match.group(2);
      if (key == null || value == null) continue;
      if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
        value = value.substring(1, value.length - 1);
      }
      result[key] = value;
    }
    return result;
  }

  static String _formatLabel({int? height, int? bandwidth}) {
    if (height != null && height > 0) {
      if (height >= 2160) return '4K';
      if (height >= 1440) return '2K';
      return '${height}P';
    }
    if (bandwidth != null && bandwidth > 0) {
      if (bandwidth >= 1000000) {
        return '${(bandwidth / 1000000).toStringAsFixed(1)}Mbps';
      }
      return '${(bandwidth / 1000).round()}kbps';
    }
    return 'SD';
  }
}
