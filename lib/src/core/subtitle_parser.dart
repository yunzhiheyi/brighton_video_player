/// A single timed subtitle cue spanning `[start, end)`.
class BrightonSubtitleCue {
  const BrightonSubtitleCue({
    required this.start,
    required this.end,
    required this.text,
  });

  final Duration start;
  final Duration end;
  final String text;

  bool isActiveAt(Duration position) => position >= start && position < end;
}

/// A parsed subtitle track (WebVTT / SRT) with fast lookup by playback position.
class BrightonSubtitleTrack {
  BrightonSubtitleTrack({
    required this.id,
    required this.label,
    required List<BrightonSubtitleCue> cues,
    this.language,
  }) : cues = List<BrightonSubtitleCue>.unmodifiable(
         List<BrightonSubtitleCue>.of(cues)
           ..sort((a, b) => a.start.compareTo(b.start)),
       );

  factory BrightonSubtitleTrack.parse({
    required String id,
    required String label,
    required String content,
    String? language,
  }) => BrightonSubtitleTrack(
    id: id,
    label: label,
    language: language,
    cues: BrightonSubtitleParser.parse(content),
  );

  final String id;
  final String label;
  final String? language;
  final List<BrightonSubtitleCue> cues;

  /// Returns all cues active at [position], in chronological order.
  List<BrightonSubtitleCue> activeCuesAt(Duration position) {
    if (cues.isEmpty) return const [];
    // Binary search for the first cue whose start is > position.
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
    final active = <BrightonSubtitleCue>[];
    for (var i = low - 1; i >= 0; i--) {
      final cue = cues[i];
      if (cue.isActiveAt(position)) {
        active.add(cue);
      } else if (position - cue.start > const Duration(minutes: 5)) {
        break;
      }
    }
    if (active.length <= 1) return active;
    return active.reversed.toList(growable: false);
  }
}

/// Pure-Dart WebVTT and SRT subtitle parser with zero external dependencies.
class BrightonSubtitleParser {
  const BrightonSubtitleParser._();

  static final RegExp _timingLine = RegExp(
    r'^\s*(\d{1,2}:\d{2}(?::\d{2})?[.,]\d{1,3})\s*-->\s*(\d{1,2}:\d{2}(?::\d{2})?[.,]\d{1,3})',
  );
  static final RegExp _markupTags = RegExp(r'<[^>]+>');

  /// Auto-detects WebVTT or SRT syntax and parses all valid cues.
  static List<BrightonSubtitleCue> parse(String content) {
    final normalized = content
        .replaceFirst('\uFEFF', '')
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n');
    final blocks = normalized.split(RegExp(r'\n{2,}'));
    final cues = <BrightonSubtitleCue>[];

    for (final rawBlock in blocks) {
      final lines = rawBlock
          .split('\n')
          .map((line) => line.trimRight())
          .where((line) => line.trim().isNotEmpty)
          .toList();
      if (lines.isEmpty) continue;

      final first = lines.first.trim();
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
      if (match == null || timingIndex < 0) continue;

      final start = _parseTimestamp(match.group(1)!);
      final end = _parseTimestamp(match.group(2)!);
      if (start == null || end == null || end <= start) continue;

      final textLines = lines
          .sublist(timingIndex + 1)
          .map(_cleanCueText)
          .where((line) => line.isNotEmpty)
          .toList();
      if (textLines.isEmpty) continue;

      cues.add(
        BrightonSubtitleCue(start: start, end: end, text: textLines.join('\n')),
      );
    }

    cues.sort((a, b) => a.start.compareTo(b.start));
    return List<BrightonSubtitleCue>.unmodifiable(cues);
  }

  /// Parses a WebVTT (`.vtt`) document.
  static List<BrightonSubtitleCue> parseWebVtt(String content) =>
      parse(content);

  /// Parses a SubRip (`.srt`) document.
  static List<BrightonSubtitleCue> parseSrt(String content) => parse(content);

  static String _cleanCueText(String line) => line
      .replaceAll(_markupTags, '')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .trim();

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
