import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'player_motion.dart';

/// Interactive, gesture-driven seek bar with smooth height/thumb expansion,
/// optional chapter notch markers, RTL support, full Slider [Semantics],
/// optional floating drag preview bubble, and optional Douyin-style centered
/// drag time readout (`current / total`).
class InteractivePlayerSeekBar extends StatefulWidget {
  const InteractivePlayerSeekBar({
    super.key,
    required this.position,
    required this.duration,
    required this.buffered,
    required this.onSeek,
    this.activeColor = Colors.white,
    this.bufferedColor = const Color(0x66FFFFFF),
    this.trackColor = const Color(0x33FFFFFF),
    this.thumbColor = Colors.white,
    this.trackHeight = 3.2,
    this.draggingTrackHeight = 5.5,
    this.thumbRadius = 5.0,
    this.draggingThumbRadius = 7.5,
    this.touchHeight = 28.0,
    this.showPreviewBubble = false,
    this.showDragTimeOverlay = false,
    this.bubbleColor,
    this.chapterFractions = const [],
    this.onDragStateChanged,
    this.onDragUpdate,
    this.semanticLabel = 'Seek timeline',
  });

  final Duration position;
  final Duration duration;
  final Duration buffered;
  final ValueChanged<Duration> onSeek;
  final Color activeColor;
  final Color bufferedColor;
  final Color trackColor;
  final Color thumbColor;
  final double trackHeight;
  final double draggingTrackHeight;
  final double thumbRadius;
  final double draggingThumbRadius;

  /// Invisible vertical hit-test height so ultra-thin bars remain easy to grab.
  final double touchHeight;
  final bool showPreviewBubble;

  /// When true, smoothly fades in a large centered `current / total` timestamp
  /// above the seek bar while dragging (Douyin / TikTok style).
  final bool showDragTimeOverlay;
  final Color? bubbleColor;
  final List<double> chapterFractions;
  final ValueChanged<bool>? onDragStateChanged;
  final ValueChanged<Duration>? onDragUpdate;
  final String semanticLabel;

  @override
  State<InteractivePlayerSeekBar> createState() =>
      _InteractivePlayerSeekBarState();
}

class _InteractivePlayerSeekBarState extends State<InteractivePlayerSeekBar> {
  bool _isDragging = false;
  double _dragFraction = 0.0;

  double get _effectiveFraction {
    if (_isDragging) return _dragFraction.clamp(0.0, 1.0);
    final totalMs = widget.duration.inMilliseconds;
    if (totalMs <= 0) return 0.0;
    return (widget.position.inMilliseconds / totalMs).clamp(0.0, 1.0);
  }

  double get _bufferedFraction {
    final totalMs = widget.duration.inMilliseconds;
    if (totalMs <= 0) return 0.0;
    return (widget.buffered.inMilliseconds / totalMs).clamp(0.0, 1.0);
  }

  Duration _fractionToDuration(double fraction) {
    final totalMs = widget.duration.inMilliseconds;
    if (totalMs <= 0) return Duration.zero;
    return Duration(milliseconds: (totalMs * fraction.clamp(0.0, 1.0)).round());
  }

  double _dxToFraction(double localDx, double width, bool isRtl) {
    if (width <= 0) return 0.0;
    final raw = (localDx / width).clamp(0.0, 1.0);
    return isRtl ? 1.0 - raw : raw;
  }

  void _updateDrag(double localDx, double width, bool isRtl) {
    if (width <= 0) return;
    final nextFraction = _dxToFraction(localDx, width, isRtl);
    setState(() => _dragFraction = nextFraction);
    widget.onDragUpdate?.call(_fractionToDuration(nextFraction));
  }

  void _startDrag(double localDx, double width, bool isRtl) {
    if (widget.duration <= Duration.zero) return;
    _isDragging = true;
    widget.onDragStateChanged?.call(true);
    _updateDrag(localDx, width, isRtl);
  }

  void _endDrag() {
    if (!_isDragging) return;
    final target = _fractionToDuration(_dragFraction);
    setState(() => _isDragging = false);
    widget.onDragStateChanged?.call(false);
    widget.onSeek(target);
  }

  void _stepByFraction(double delta) {
    if (widget.duration <= Duration.zero) return;
    final next = (_effectiveFraction + delta).clamp(0.0, 1.0);
    widget.onSeek(_fractionToDuration(next));
  }

  @override
  Widget build(BuildContext context) {
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final fraction = _effectiveFraction;
        final activeWidth = (width * fraction).clamp(0.0, width);
        final thumbX = isRtl ? (width - activeWidth) : activeWidth;
        final previewTime = formatPlayerDuration(_fractionToDuration(fraction));
        final totalTime = formatPlayerDuration(widget.duration);
        final bubbleWidth = previewTime.length > 5 ? 64.0 : 50.0;
        final bubbleLeft = (thumbX - bubbleWidth / 2)
            .clamp(0.0, math.max(0.0, width - bubbleWidth))
            .toDouble();
        final currentRadius = _isDragging
            ? widget.draggingThumbRadius
            : widget.thumbRadius;
        final targetTrackHeight = _isDragging
            ? widget.draggingTrackHeight
            : widget.trackHeight;
        final canStep = widget.duration > Duration.zero;
        final increasedTime = formatPlayerDuration(
          _fractionToDuration((fraction + 0.05).clamp(0.0, 1.0)),
        );
        final decreasedTime = formatPlayerDuration(
          _fractionToDuration((fraction - 0.05).clamp(0.0, 1.0)),
        );

        return Semantics(
          slider: true,
          label: widget.semanticLabel,
          value: '$previewTime / $totalTime',
          increasedValue: canStep ? '$increasedTime / $totalTime' : null,
          decreasedValue: canStep ? '$decreasedTime / $totalTime' : null,
          onIncrease: canStep ? () => _stepByFraction(0.05) : null,
          onDecrease: canStep ? () => _stepByFraction(-0.05) : null,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (details) {
              if (widget.duration <= Duration.zero || width <= 0) return;
              final frac = _dxToFraction(
                details.localPosition.dx,
                width,
                isRtl,
              );
              widget.onSeek(_fractionToDuration(frac));
            },
            onHorizontalDragStart: (details) =>
                _startDrag(details.localPosition.dx, width, isRtl),
            onHorizontalDragUpdate: (details) =>
                _updateDrag(details.localPosition.dx, width, isRtl),
            onHorizontalDragEnd: (_) => _endDrag(),
            onHorizontalDragCancel: () {
              if (_isDragging) {
                setState(() => _isDragging = false);
                widget.onDragStateChanged?.call(false);
              }
            },
            child: RepaintBoundary(
              child: SizedBox(
                height: widget.touchHeight,
                child: TweenAnimationBuilder<double>(
                  tween: Tween<double>(end: targetTrackHeight),
                  duration: const Duration(milliseconds: 160),
                  curve: Curves.easeOutCubic,
                  builder: (context, animatedTrackHeight, _) {
                    return Stack(
                      clipBehavior: Clip.none,
                      alignment: isRtl
                          ? Alignment.centerRight
                          : Alignment.centerLeft,
                      children: [
                        Container(
                          height: animatedTrackHeight,
                          width: width,
                          decoration: BoxDecoration(
                            color: widget.trackColor,
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                        Container(
                          height: animatedTrackHeight,
                          width: width * _bufferedFraction,
                          decoration: BoxDecoration(
                            color: widget.bufferedColor,
                            borderRadius: BorderRadius.circular(999),
                          ),
                        ),
                        Container(
                          height: animatedTrackHeight,
                          width: activeWidth,
                          decoration: BoxDecoration(
                            color: widget.activeColor,
                            borderRadius: BorderRadius.circular(999),
                            boxShadow: _isDragging
                                ? [
                                    BoxShadow(
                                      color: widget.activeColor.withValues(
                                        alpha: 0.55,
                                      ),
                                      blurRadius: 8,
                                    ),
                                  ]
                                : null,
                          ),
                        ),
                        for (final chapter in widget.chapterFractions)
                          if (chapter > 0.02 && chapter < 0.98)
                            Positioned(
                              left:
                                  (isRtl
                                      ? width * (1.0 - chapter)
                                      : width * chapter) -
                                  1,
                              child: Container(
                                width: 2,
                                height: animatedTrackHeight + 2,
                                decoration: BoxDecoration(
                                  color: Colors.black54,
                                  borderRadius: BorderRadius.circular(1),
                                ),
                              ),
                            ),
                        Positioned(
                          left: (thumbX - currentRadius).clamp(
                            0.0,
                            math.max(0.0, width - currentRadius * 2),
                          ),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 160),
                            curve: Curves.easeOutBack,
                            width: currentRadius * 2,
                            height: currentRadius * 2,
                            decoration: BoxDecoration(
                              color: currentRadius > 0.01
                                  ? widget.thumbColor
                                  : Colors.transparent,
                              shape: BoxShape.circle,
                              boxShadow: currentRadius > 0.01
                                  ? [
                                      BoxShadow(
                                        color: widget.activeColor.withValues(
                                          alpha: _isDragging ? 0.65 : 0.35,
                                        ),
                                        blurRadius: _isDragging ? 12 : 4,
                                        spreadRadius: _isDragging ? 2 : 0,
                                      ),
                                    ]
                                  : null,
                            ),
                          ),
                        ),
                        if (widget.showDragTimeOverlay)
                          Positioned(
                            left: 0,
                            right: 0,
                            bottom: widget.touchHeight + 24,
                            child: IgnorePointer(
                              child: Center(
                                child: AnimatedScale(
                                  scale: _isDragging ? 1.0 : 0.9,
                                  duration: const Duration(milliseconds: 150),
                                  curve: Curves.easeOutCubic,
                                  child: AnimatedOpacity(
                                    opacity: _isDragging ? 1.0 : 0.0,
                                    duration: const Duration(milliseconds: 130),
                                    child: Text.rich(
                                      TextSpan(
                                        children: [
                                          TextSpan(
                                            text: previewTime,
                                            style: const TextStyle(
                                              color: Colors.white,
                                              fontSize: 22,
                                              fontWeight: FontWeight.w700,
                                              fontFeatures: [
                                                FontFeature.tabularFigures(),
                                              ],
                                              shadows: [
                                                Shadow(
                                                  color: Colors.black54,
                                                  blurRadius: 10,
                                                ),
                                              ],
                                            ),
                                          ),
                                          const TextSpan(
                                            text: '  /  ',
                                            style: TextStyle(
                                              color: Color(0x99FFFFFF),
                                              fontSize: 22,
                                              fontWeight: FontWeight.w500,
                                            ),
                                          ),
                                          TextSpan(
                                            text: totalTime,
                                            style: const TextStyle(
                                              color: Color(0xB3FFFFFF),
                                              fontSize: 22,
                                              fontWeight: FontWeight.w600,
                                              fontFeatures: [
                                                FontFeature.tabularFigures(),
                                              ],
                                              shadows: [
                                                Shadow(
                                                  color: Colors.black54,
                                                  blurRadius: 10,
                                                ),
                                              ],
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        if (widget.showPreviewBubble)
                          Positioned(
                            left: bubbleLeft,
                            top: -30,
                            child: IgnorePointer(
                              child: AnimatedScale(
                                scale: _isDragging ? 1.0 : 0.75,
                                duration: const Duration(milliseconds: 160),
                                curve: Curves.easeOutBack,
                                child: AnimatedOpacity(
                                  opacity: _isDragging ? 1.0 : 0.0,
                                  duration: const Duration(milliseconds: 140),
                                  child: Container(
                                    width: bubbleWidth,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 3,
                                    ),
                                    alignment: Alignment.center,
                                    decoration: BoxDecoration(
                                      color:
                                          widget.bubbleColor ??
                                          widget.activeColor,
                                      borderRadius: BorderRadius.circular(6),
                                      boxShadow: const [
                                        BoxShadow(
                                          color: Colors.black38,
                                          blurRadius: 8,
                                          offset: Offset(0, 2),
                                        ),
                                      ],
                                    ),
                                    child: Text(
                                      previewTime,
                                      style: const TextStyle(
                                        color: Colors.white,
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        fontFeatures: [
                                          FontFeature.tabularFigures(),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
