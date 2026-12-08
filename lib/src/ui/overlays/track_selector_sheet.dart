import 'package:flutter/material.dart';

import '../../core/hls_manifest_parser.dart';
import '../../core/player_strings.dart';
import '../../core/subtitle_parser.dart';

/// Result returned by [showBrightonSubtitleSheet], distinguishing an explicit
/// "Off" choice (`track == null`) from dismissing the sheet (`null` result).
class BrightonSubtitleSelection {
  const BrightonSubtitleSelection(this.track);
  final BrightonSubtitleTrack? track;
  bool get isOff => track == null;
}

/// Displays a sleek dark bottom sheet for selecting a [BrightonQualityTrack]
/// (e.g. HLS renditions parsed by [BrightonHlsManifestLoader]).
Future<BrightonQualityTrack?> showBrightonQualitySheet(
  BuildContext context, {
  required List<BrightonQualityTrack> tracks,
  BrightonQualityTrack? selected,
  String? title,
  BrightonPlayerStrings? strings,
}) {
  final effectiveStrings = strings ?? BrightonPlayerStrings.en;
  final resolvedTitle = title ?? effectiveStrings.qualityTitle;
  return showModalBottomSheet<BrightonQualityTrack>(
    context: context,
    backgroundColor: const Color(0xFF141821),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
    ),
    builder: (context) => SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _SheetHandle(),
            const SizedBox(height: 12),
            Text(
              resolvedTitle,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 15,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            for (final track in tracks)
              _SelectorRow(
                label: track.label,
                subtitle: _formatQualitySubtitle(track, effectiveStrings),
                selected: selected?.id == track.id,
                onTap: () => Navigator.of(context).pop(track),
              ),
          ],
        ),
      ),
    ),
  );
}

/// Displays a sleek dark bottom sheet for switching between
/// [BrightonSubtitleTrack] options or turning captions off.
Future<BrightonSubtitleSelection?> showBrightonSubtitleSheet(
  BuildContext context, {
  required List<BrightonSubtitleTrack> tracks,
  BrightonSubtitleTrack? selected,
  String? title,
  String? offLabel,
  BrightonPlayerStrings? strings,
}) {
  final effectiveStrings = strings ?? BrightonPlayerStrings.en;
  final resolvedTitle = title ?? effectiveStrings.subtitlesTitle;
  final resolvedOffLabel = offLabel ?? effectiveStrings.subtitlesOff;
  return showModalBottomSheet<BrightonSubtitleSelection>(
    context: context,
    backgroundColor: const Color(0xFF141821),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
    ),
    builder: (context) => SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _SheetHandle(),
            const SizedBox(height: 12),
            Text(
              resolvedTitle,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 15,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            _SelectorRow(
              label: resolvedOffLabel,
              selected: selected == null,
              onTap: () => Navigator.of(
                context,
              ).pop(const BrightonSubtitleSelection(null)),
            ),
            for (final track in tracks)
              _SelectorRow(
                label: track.label,
                subtitle: track.language?.toUpperCase(),
                selected: selected?.id == track.id,
                onTap: () =>
                    Navigator.of(context).pop(BrightonSubtitleSelection(track)),
              ),
          ],
        ),
      ),
    ),
  );
}

/// Displays a sleek dark bottom sheet for switching between native
/// [BrightonAudioTrack] options reported by ExoPlayer / AVFoundation.
Future<BrightonAudioTrack?> showBrightonAudioTrackSheet(
  BuildContext context, {
  required List<BrightonAudioTrack> tracks,
  BrightonAudioTrack? selected,
  String? title,
  BrightonPlayerStrings? strings,
}) {
  final effectiveStrings = strings ?? BrightonPlayerStrings.en;
  final resolvedTitle = title ?? effectiveStrings.audioTracksTitle;
  return showModalBottomSheet<BrightonAudioTrack>(
    context: context,
    backgroundColor: const Color(0xFF141821),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
    ),
    builder: (context) => SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _SheetHandle(),
            const SizedBox(height: 12),
            Text(
              resolvedTitle,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 15,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            for (final track in tracks)
              _SelectorRow(
                label: track.displayLabel(
                  fallback: effectiveStrings.audioTrackDefault,
                ),
                subtitle: _formatAudioSubtitle(track),
                selected:
                    selected?.id == track.id ||
                    (selected == null && track.isSelected),
                onTap: () => Navigator.of(context).pop(track),
              ),
          ],
        ),
      ),
    ),
  );
}

String? _formatAudioSubtitle(BrightonAudioTrack track) {
  final parts = <String>[];
  final lang = track.language?.trim();
  if (lang != null && lang.isNotEmpty) {
    parts.add(lang.toUpperCase());
  }
  if (track.bitrate != null && track.bitrate! > 0) {
    parts.add('${(track.bitrate! / 1000).round()} kbps');
  }
  if (track.codec != null && track.codec!.trim().isNotEmpty) {
    parts.add(track.codec!.trim());
  }
  return parts.isEmpty ? null : parts.join(' · ');
}

String? _formatQualitySubtitle(
  BrightonQualityTrack track,
  BrightonPlayerStrings strings,
) {
  if (track.isAuto) return strings.qualityAdaptive;
  final parts = <String>[];
  if (track.width != null && track.height != null) {
    parts.add('${track.width}×${track.height}');
  }
  if (track.bandwidth != null && track.bandwidth! > 0) {
    final mbps = track.bandwidth! / 1000000;
    parts.add(
      mbps >= 1.0
          ? '${mbps.toStringAsFixed(1)} Mbps'
          : '${(track.bandwidth! / 1000).round()} kbps',
    );
  }
  return parts.isEmpty ? null : parts.join(' · ');
}

class _SheetHandle extends StatelessWidget {
  const _SheetHandle();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        width: 36,
        height: 4,
        decoration: BoxDecoration(
          color: Colors.white24,
          borderRadius: BorderRadius.circular(999),
        ),
      ),
    );
  }
}

class _SelectorRow extends StatelessWidget {
  const _SelectorRow({
    required this.label,
    required this.selected,
    required this.onTap,
    this.subtitle,
  });

  final String label;
  final String? subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    label,
                    style: TextStyle(
                      color: selected ? const Color(0xFF38BDF8) : Colors.white,
                      fontSize: 14,
                      fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      style: const TextStyle(
                        color: Colors.white54,
                        fontSize: 11.5,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (selected)
              const Icon(
                Icons.check_rounded,
                color: Color(0xFF38BDF8),
                size: 18,
              ),
          ],
        ),
      ),
    );
  }
}
