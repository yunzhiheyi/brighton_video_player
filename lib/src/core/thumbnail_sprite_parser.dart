import 'dart:ui' show Rect;

import 'remote_media_loader.dart';

/// A timed thumbnail cue from a WebVTT sprite or individual-frame track.
class BrightonThumbnailCue {
  const BrightonThumbnailCue({
    required this.start,
    required this.end,
    required this.imageUri,
    this.cropRect,
  });

  final Duration start;
  final Duration end;

  /// Resolved image URI (with any `#xywh=...` fragment stripped).
  final Uri imageUri;

  /// Optional `#xywh=x,y,w,h` sprite crop rectangle in image pixels.
  final Rect? cropRect;

  bool isActiveAt(Duration position) => position >= start && position < end;
}

/// A sorted collection of [BrightonThumbnailCue]s with $O(\log n)$ lookup for
/// scrubbing preview overlays.
class BrightonThumbnailTrack {
  BrightonThumbnailTrack(List<BrightonThumbnailCue> cues)
    : cues = List<BrightonThumbnailCue>.unmodifiable(
        List<BrightonThumbnailCue>.of(cues)
          ..sort((a, b) => a.start.compareTo(b.start)),
      );

  factory BrightonThumbnailTrack.parseWebVtt(
    String content, {
    required Uri baseUri,
  }) => BrightonThumbnailTrack(
    BrightonThumbnailSpriteParser.parse(content, baseUri: baseUri),
  );

  /// Fetches and parses a remote WebVTT thumbnail sprite track.
  static Future<BrightonThumbnailTrack> loadFromUrl(
    Uri vttUri, {
    Map<String, String> headers = const {},
    Duration timeout = const Duration(seconds: 8),
    BrightonRemoteTextFetcher? fetcher,
  }) async {
    final content = fetcher != null
        ? await fetcher(vttUri, headers: headers)
        : await fetchBrightonRemoteText(
            vttUri,
            headers: headers,
            timeout: timeout,
          );
    return BrightonThumbnailTrack.parseWebVtt(content, baseUri: vttUri);
  }

  final List<BrightonThumbnailCue> cues;

  bool get isEmpty => cues.isEmpty;
  bool get isNotEmpty => cues.isNotEmpty;

  /// Returns the cue active at [position], optionally falling back to the
  /// nearest cue at the start/end boundaries when scrubbing to `0:00` or EOF.
  BrightonThumbnailCue? cueAt(
    Duration position, {
    bool fallbackToNearest = true,
  }) {
    if (cues.isEmpty) return null;
    var low = 0;
    var high = cues.length;
    while (low < high) {
      final mid = (low + high) >> 1;
      if (cues[mid].start <= position) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    final index = low - 1;
    if (index >= 0) {
      final candidate = cues[index];
      if (candidate.isActiveAt(position) || fallbackToNearest) {
        return candidate;
      }
    }
    return fallbackToNearest ? cues.first : null;
  }
}

/// Pure-Dart WebVTT thumbnail sprite parser supporting `#xywh=x,y,w,h`
/// coordinates as well as per-cue image URLs.
class BrightonThumbnailSpriteParser {
  const BrightonThumbnailSpriteParser._();

  static final RegExp _timingLine = RegExp(
    r'^\s*(\d{1,2}:\d{2}(?::\d{2})?[.,]\d{1,3})\s*-->\s*(\d{1,2}:\d{2}(?::\d{2})?[.,]\d{1,3})',
  );
  static final RegExp _xywhPattern = RegExp(
    r'^xywh=(\d+(?:\.\d+)?),(\d+(?:\.\d+)?),(\d+(?:\.\d+)?),(\d+(?:\.\d+)?)$',
  );

  static List<BrightonThumbnailCue> parse(
    String content, {
    required Uri baseUri,
  }) {
    final normalized = content
        .replaceFirst('\uFEFF', '')
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n');
    final blocks = normalized.split(RegExp(r'\n{2,}'));
    final cues = <BrightonThumbnailCue>[];

    for (final rawBlock in blocks) {
      final lines = rawBlock
          .split('\n')
          .map((line) => line.trim())
          .where((line) => line.isNotEmpty)
          .toList();
      if (lines.isEmpty) continue;

      final first = lines.first;
      if (first.startsWith('WEBVTT') ||
          first.startsWith('NOTE') ||
          first.startsWith('STYLE') ||
          first.startsWith('REGION')) {
        continue;
      }

      var timingIndex = -1;
      RegExpMatch? match;
      for (var i = 0; i < lines.length && i < 2; i++) {
        final candidate = _timingLine.firstMatch(lines[i]);
        if (candidate != null) {
          timingIndex = i;
          match = candidate;
          break;
        }
      }
      if (match == null || timingIndex < 0 || timingIndex + 1 >= lines.length) {
        continue;
      }

      final start = _parseTimestamp(match.group(1)!);
      final end = _parseTimestamp(match.group(2)!);
      if (start == null || end == null || end <= start) continue;

      final payload = lines[timingIndex + 1];
      if (payload.isEmpty) continue;

      final hashIndex = payload.indexOf('#');
      final rawUrl = hashIndex >= 0 ? payload.substring(0, hashIndex) : payload;
      final fragment = hashIndex >= 0 ? payload.substring(hashIndex + 1) : null;
      if (rawUrl.isEmpty) continue;

      Rect? cropRect;
      if (fragment != null) {
        final xywh = _xywhPattern.firstMatch(fragment.trim());
        if (xywh != null) {
          final x = double.parse(xywh.group(1)!);
          final y = double.parse(xywh.group(2)!);
          final w = double.parse(xywh.group(3)!);
          final h = double.parse(xywh.group(4)!);
          if (w > 0 && h > 0) {
            cropRect = Rect.fromLTWH(x, y, w, h);
          }
        }
      }

      cues.add(
        BrightonThumbnailCue(
          start: start,
          end: end,
          imageUri: baseUri.resolve(rawUrl).removeFragment(),
          cropRect: cropRect,
        ),
      );
    }

    cues.sort((a, b) => a.start.compareTo(b.start));
    return List<BrightonThumbnailCue>.unmodifiable(cues);
  }

  static Duration? _parseTimestamp(String raw) {
    final normalized = raw.trim().replaceAll(',', '.');
    final dotIndex = normalized.lastIndexOf('.');
    if (dotIndex < 0) return null;
    final timePart = normalized.substring(0, dotIndex);
    final msRaw = normalized.substring(dotIndex + 1).padRight(3, '0');
    final milliseconds = int.tryParse(msRaw.substring(0, 3));
    if (milliseconds == null) return null;

    final parts = timePart.split(':');
    int hours = 0;
    int minutes = 0;
    int seconds = 0;
    if (parts.length == 3) {
      hours = int.tryParse(parts[0]) ?? -1;
      minutes = int.tryParse(parts[1]) ?? -1;
      seconds = int.tryParse(parts[2]) ?? -1;
    } else if (parts.length == 2) {
      minutes = int.tryParse(parts[0]) ?? -1;
      seconds = int.tryParse(parts[1]) ?? -1;
    } else {
      return null;
    }
    if (hours < 0 || minutes < 0 || seconds < 0) return null;
    return Duration(
      hours: hours,
      minutes: minutes,
      seconds: seconds,
      milliseconds: milliseconds,
    );
  }
}
