import 'dart:ui';

import 'package:flutter/material.dart';

import '../atoms/player_motion.dart';

/// Active gesture feedback mode displayed by [PlayerGestureHud].
enum PlayerGestureKind { seek, brightness, volume }

/// Icon-only frosted floating HUD shown while dragging horizontally to seek
/// or vertically on the left/right half to adjust brightness or volume.
class PlayerGestureHud extends StatelessWidget {
  const PlayerGestureHud({
    super.key,
    required this.visible,
    required this.kind,
    this.seekPosition = Duration.zero,
    this.seekDelta = Duration.zero,
    this.duration = Duration.zero,
    this.level = 1.0,
  });

  final bool visible;
  final PlayerGestureKind kind;
  final Duration seekPosition;
  final Duration seekDelta;
  final Duration duration;
  final double level;

  @override
  Widget build(BuildContext context) {
    if (!visible) return const SizedBox.shrink();
    final curve = visible ? Curves.easeOutBack : Curves.easeInCubic;
    final animDuration = visible
        ? const Duration(milliseconds: 190)
        : const Duration(milliseconds: 220);

    final (IconData icon, double fraction, Color fillColor) = switch (kind) {
      PlayerGestureKind.seek => (
        seekDelta.isNegative
            ? Icons.fast_rewind_rounded
            : Icons.fast_forward_rounded,
        duration.inMilliseconds > 0
            ? (seekPosition.inMilliseconds / duration.inMilliseconds).clamp(
                0.0,
                1.0,
              )
            : 0.0,
        Colors.white,
      ),
      PlayerGestureKind.brightness => (
        _brightnessIcon(level),
        level.clamp(0.0, 1.0),
        const Color(0xFFFFD666),
      ),
      PlayerGestureKind.volume => (
        _volumeIcon(level),
        level.clamp(0.0, 1.0),
        Colors.white,
      ),
    };

    return IgnorePointer(
      child: Center(
        child: AnimatedScale(
          scale: visible ? 1.0 : 0.86,
          duration: animDuration,
          curve: curve,
          child: AnimatedOpacity(
            opacity: visible ? 1.0 : 0.0,
            duration: Duration(milliseconds: visible ? 140 : 200),
            curve: Curves.easeOutCubic,
            child: FrostedGlassPill(
              borderRadius: 16,
              tintColor: const Color(0x8A12151C),
              borderColor: const Color(0x36FFFFFF),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: SizedBox(
                width:
                    kind == PlayerGestureKind.seek && duration > Duration.zero
                    ? 124
                    : 96,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    AnimatedSwitcher(
                      duration: const Duration(milliseconds: 150),
                      child: Icon(
                        icon,
                        key: ValueKey(icon),
                        color: fillColor,
                        size: 20,
                      ),
                    ),
                    if (kind == PlayerGestureKind.seek &&
                        duration > Duration.zero) ...[
                      const SizedBox(height: 4),
                      Text(
                        '${formatPlayerDuration(seekPosition)} / ${formatPlayerDuration(duration)}',
                        maxLines: 1,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    _buildBar(fraction: fraction, fillColor: fillColor),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBar({required double fraction, required Color fillColor}) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final totalWidth = constraints.maxWidth;
        return Container(
          height: 3.8,
          width: totalWidth,
          decoration: BoxDecoration(
            color: const Color(0x33FFFFFF),
            borderRadius: BorderRadius.circular(999),
          ),
          alignment: Alignment.centerLeft,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 60),
            curve: Curves.easeOut,
            height: 3.8,
            width: totalWidth * fraction.clamp(0.0, 1.0),
            decoration: BoxDecoration(
              color: fillColor,
              borderRadius: BorderRadius.circular(999),
              boxShadow: [
                BoxShadow(
                  color: fillColor.withValues(alpha: 0.45),
                  blurRadius: 6,
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  static IconData _brightnessIcon(double level) {
    if (level <= 0.33) return Icons.brightness_low_rounded;
    if (level <= 0.68) return Icons.brightness_medium_rounded;
    return Icons.brightness_high_rounded;
  }

  static IconData _volumeIcon(double level) {
    if (level <= 0.01) return Icons.volume_off_rounded;
    if (level <= 0.5) return Icons.volume_down_rounded;
    return Icons.volume_up_rounded;
  }
}

/// Top-center icon-only frosted capsule with a cascading three-chevron wave
/// shown while long-pressing to boost playback speed.
class LongPressSpeedPill extends StatefulWidget {
  const LongPressSpeedPill({
    super.key,
    required this.visible,
    this.speed = 2.0,
    this.topInset = 12.0,
  });

  final bool visible;
  final double speed;
  final double topInset;

  @override
  State<LongPressSpeedPill> createState() => _LongPressSpeedPillState();
}

class _LongPressSpeedPillState extends State<LongPressSpeedPill>
    with SingleTickerProviderStateMixin {
  late final AnimationController _wave = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );

  @override
  void initState() {
    super.initState();
    if (widget.visible) _wave.repeat();
  }

  @override
  void didUpdateWidget(covariant LongPressSpeedPill oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible && !_wave.isAnimating) {
      _wave.repeat();
    } else if (!widget.visible && _wave.isAnimating) {
      _wave.stop();
    }
  }

  @override
  void dispose() {
    _wave.dispose();
    super.dispose();
  }

  double _chevronOpacity(double phase, int index) {
    final shifted = (phase - index * 0.24) % 1.0;
    final normalized = shifted < 0 ? shifted + 1.0 : shifted;
    if (normalized < 0.35) {
      return 0.3 + 0.7 * (normalized / 0.35);
    }
    if (normalized < 0.7) {
      return 1.0 - 0.7 * ((normalized - 0.35) / 0.35);
    }
    return 0.3;
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.visible) return const SizedBox.shrink();
    final curve = widget.visible ? Curves.easeOutBack : Curves.easeInCubic;

    return IgnorePointer(
      child: Align(
        alignment: Alignment.topCenter,
        child: Padding(
          padding: EdgeInsets.only(top: widget.topInset),
          child: AnimatedSlide(
            offset: widget.visible ? Offset.zero : const Offset(0, -0.45),
            duration: const Duration(milliseconds: 220),
            curve: curve,
            child: AnimatedScale(
              scale: widget.visible ? 1.0 : 0.85,
              duration: const Duration(milliseconds: 220),
              curve: curve,
              child: AnimatedOpacity(
                opacity: widget.visible ? 1.0 : 0.0,
                duration: const Duration(milliseconds: 170),
                curve: Curves.easeOutCubic,
                child: FrostedGlassPill(
                  borderRadius: 999,
                  tintColor: const Color(0x8C12151C),
                  borderColor: const Color(0x3DFFFFFF),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  child: AnimatedBuilder(
                    animation: _wave,
                    builder: (context, _) {
                      final phase = _wave.value;
                      return Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.speed_rounded,
                            color: Colors.white,
                            size: 15,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            formatPlaybackSpeed(widget.speed),
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                          const SizedBox(width: 2),
                          for (var i = 0; i < 3; i++)
                            Opacity(
                              opacity: _chevronOpacity(phase, i),
                              child: const Icon(
                                Icons.chevron_right_rounded,
                                color: Colors.white,
                                size: 15,
                              ),
                            ),
                        ],
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Icon-only radial ripple feedback shown on the left or right third of the
/// player when the user double-taps to seek backward or forward.
class DoubleTapSeekRipple extends StatefulWidget {
  const DoubleTapSeekRipple({
    super.key,
    required this.visible,
    required this.forward,
    required this.pulseId,
  });

  final bool visible;
  final bool forward;
  final int pulseId;

  @override
  State<DoubleTapSeekRipple> createState() => _DoubleTapSeekRippleState();
}

class _DoubleTapSeekRippleState extends State<DoubleTapSeekRipple>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ripple = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 420),
  );

  @override
  void didUpdateWidget(covariant DoubleTapSeekRipple oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.visible && widget.pulseId != oldWidget.pulseId) {
      _ripple.forward(from: 0.0);
    }
  }

  @override
  void dispose() {
    _ripple.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.visible) return const SizedBox.shrink();
    return IgnorePointer(
      child: AnimatedOpacity(
        opacity: widget.visible ? 1.0 : 0.0,
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        child: Align(
          alignment: widget.forward
              ? Alignment.centerRight
              : Alignment.centerLeft,
          child: FractionallySizedBox(
            widthFactor: 0.34,
            heightFactor: 1.0,
            child: AnimatedBuilder(
              animation: _ripple,
              builder: (context, _) {
                final t = _ripple.value;
                final ringScale =
                    0.72 + 0.55 * Curves.easeOutCubic.transform(t);
                final ringOpacity = (1.0 - t).clamp(0.0, 1.0) * 0.4;
                final iconScale = t < 0.35
                    ? 0.85 + 0.25 * (t / 0.35)
                    : 1.1 - 0.1 * ((t - 0.35) / 0.65);

                return DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: widget.forward
                          ? const Alignment(0.7, 0)
                          : const Alignment(-0.7, 0),
                      radius: 0.95,
                      colors: const [Color(0x40FFFFFF), Color(0x00FFFFFF)],
                    ),
                  ),
                  child: Center(
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        if (ringOpacity > 0.01)
                          Transform.scale(
                            scale: ringScale,
                            child: Opacity(
                              opacity: ringOpacity,
                              child: Container(
                                width: 62,
                                height: 62,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: Colors.white,
                                    width: 1.8,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        Transform.scale(
                          scale: iconScale,
                          child: ClipOval(
                            child: BackdropFilter(
                              filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
                              child: Container(
                                width: 42,
                                height: 42,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: const Color(0x6612151C),
                                  border: Border.all(
                                    color: const Color(0x3DFFFFFF),
                                    width: 0.85,
                                  ),
                                ),
                                child: Center(
                                  child: Icon(
                                    widget.forward
                                        ? Icons.forward_10_rounded
                                        : Icons.replay_10_rounded,
                                    color: Colors.white,
                                    size: 21,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
