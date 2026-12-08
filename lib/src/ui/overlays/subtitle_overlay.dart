import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../controller.dart';
import '../../core/subtitle_parser.dart';
import 'player_ui_scope.dart';

/// Visual styling options for [BrightonSubtitleOverlay].
class BrightonSubtitleStyle {
  const BrightonSubtitleStyle({
    this.textStyle = const TextStyle(
      color: Colors.white,
      fontSize: 13.5,
      height: 1.35,
      fontWeight: FontWeight.w500,
      shadows: [Shadow(color: Colors.black87, blurRadius: 4)],
    ),
    this.backgroundColor = const Color(0xA6000000),
    this.borderRadius = const BorderRadius.all(Radius.circular(6)),
    this.padding = const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
    this.bottomMargin = 54.0,
    this.horizontalMargin = 20.0,
    this.maxLines = 3,
  });

  final TextStyle textStyle;
  final Color backgroundColor;
  final BorderRadius borderRadius;
  final EdgeInsetsGeometry padding;
  final double bottomMargin;
  final double horizontalMargin;
  final int maxLines;
}

/// Non-interactive subtitle rendering overlay driven by [BrightonVideoController].
///
/// Mount inside `BrightonVideoPlayer(overlays: [...])` to render WebVTT or SRT
/// captions cleanly above the video surface and below player controls.
class BrightonSubtitleOverlay extends StatelessWidget {
  const BrightonSubtitleOverlay({
    super.key,
    required this.controller,
    required this.track,
    this.visible = true,
    this.offset = Duration.zero,
    this.style = const BrightonSubtitleStyle(),
  });

  final BrightonVideoController controller;
  final BrightonSubtitleTrack? track;
  final bool visible;

  /// Optional sync offset added to `controller.position` when matching cues.
  final Duration offset;
  final BrightonSubtitleStyle style;

  @override
  Widget build(BuildContext context) {
    final activeTrack = track;
    if (!visible || activeTrack == null || activeTrack.cues.isEmpty) {
      return const SizedBox.shrink();
    }
    return IgnorePointer(
      child: AnimatedBuilder(
        animation: controller,
        builder: (context, _) {
          final adjusted = controller.position + offset;
          final position = adjusted.isNegative ? Duration.zero : adjusted;
          final cues = activeTrack.activeCuesAt(position);
          final text = cues.map((cue) => cue.text).join('\n');

          final scope = BrightonPlayerUiScope.maybeOf(context);
          final bottomMargin = scope == null
              ? style.bottomMargin
              : (scope.controlsVisible
                    ? math.max(style.bottomMargin, scope.bottomBarInset + 14.0)
                    : math.min(style.bottomMargin, 20.0));
          return Align(
            alignment: Alignment.bottomCenter,
            child: AnimatedPadding(
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              padding: EdgeInsets.fromLTRB(
                style.horizontalMargin,
                0,
                style.horizontalMargin,
                bottomMargin,
              ),
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 140),
                child: text.isEmpty
                    ? const SizedBox.shrink(key: ValueKey('empty'))
                    : DecoratedBox(
                        key: ValueKey(text),
                        decoration: BoxDecoration(
                          color: style.backgroundColor,
                          borderRadius: style.borderRadius,
                        ),
                        child: Padding(
                          padding: style.padding,
                          child: Text(
                            text,
                            textAlign: TextAlign.center,
                            maxLines: style.maxLines,
                            overflow: TextOverflow.ellipsis,
                            style: style.textStyle,
                          ),
                        ),
                      ),
              ),
            ),
          );
        },
      ),
    );
  }
}
