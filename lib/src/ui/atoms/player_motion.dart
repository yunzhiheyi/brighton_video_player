import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Formats a [Duration] into `MM:SS` or `H:MM:SS` with zero-padded components.
String formatPlayerDuration(Duration duration) {
  final clamped = duration.isNegative ? Duration.zero : duration;
  final totalSeconds = clamped.inSeconds;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  String twoDigits(int n) => n.toString().padLeft(2, '0');
  if (hours > 0) {
    return '$hours:${twoDigits(minutes)}:${twoDigits(seconds)}';
  }
  return '${twoDigits(minutes)}:${twoDigits(seconds)}';
}

/// Formats a playback speed multiplier cleanly, e.g. `1.0x`, `1.25x`, `1.5x`.
String formatPlaybackSpeed(double speed) {
  final roundedTwo = (speed * 100).round();
  if (roundedTwo % 10 == 0) {
    return '${speed.toStringAsFixed(1)}x';
  }
  return '${speed.toStringAsFixed(2)}x';
}

/// Returns true when the player viewport should render its compact portrait
/// layout rather than the wide landscape layout.
bool isPortraitPlayerLayout(BoxConstraints constraints, BuildContext context) {
  final hasBoundedWidth =
      constraints.hasBoundedWidth && constraints.maxWidth > 0;
  final hasBoundedHeight =
      constraints.hasBoundedHeight && constraints.maxHeight > 0;
  if (hasBoundedWidth && hasBoundedHeight) {
    if (constraints.maxWidth >= 600) return false;
    if (constraints.maxWidth < constraints.maxHeight * 0.92) return true;
    if (constraints.maxWidth < 420) return true;
    return false;
  }
  return MediaQuery.orientationOf(context) == Orientation.portrait;
}

/// Returns the closest standard Material skip icon for [seconds].
IconData skipIconForSeconds({required bool forward, required int seconds}) {
  if (seconds <= 5) {
    return forward ? Icons.forward_5_rounded : Icons.replay_5_rounded;
  }
  if (seconds >= 30) {
    return forward ? Icons.forward_30_rounded : Icons.replay_30_rounded;
  }
  return forward ? Icons.forward_10_rounded : Icons.replay_10_rounded;
}

/// Smoothly reveals or hides overlay chrome with slide, scale, and opacity
/// choreography while disabling hit-testing when hidden.
class AnimatedChromeReveal extends StatelessWidget {
  const AnimatedChromeReveal({
    super.key,
    required this.visible,
    required this.child,
    this.slideOffset = Offset.zero,
    this.hiddenScale = 0.96,
    this.duration = const Duration(milliseconds: 260),
  });

  final bool visible;
  final Widget child;
  final Offset slideOffset;
  final double hiddenScale;
  final Duration duration;

  @override
  Widget build(BuildContext context) {
    final curve = visible ? Curves.easeOutCubic : Curves.easeInCubic;
    return ExcludeSemantics(
      excluding: !visible,
      child: IgnorePointer(
        ignoring: !visible,
        child: AnimatedSlide(
          offset: visible ? Offset.zero : slideOffset,
          duration: duration,
          curve: curve,
          child: AnimatedScale(
            scale: visible ? 1.0 : hiddenScale,
            duration: duration,
            curve: curve,
            child: AnimatedOpacity(
              opacity: visible ? 1.0 : 0.0,
              duration: Duration(
                milliseconds: (duration.inMilliseconds * 0.85).round(),
              ),
              curve: curve,
              child: child,
            ),
          ),
        ),
      ),
    );
  }
}

/// Tactile button with spring press-down scaling and optional light haptic tick.
class SpringTapButton extends StatefulWidget {
  const SpringTapButton({
    super.key,
    required this.onTap,
    required this.child,
    this.tooltip,
    this.semanticLabel,
    this.pressedScale = 0.88,
    this.enableHaptic = false,
  });

  final VoidCallback? onTap;
  final Widget child;
  final String? tooltip;
  final String? semanticLabel;
  final double pressedScale;
  final bool enableHaptic;

  @override
  State<SpringTapButton> createState() => _SpringTapButtonState();
}

class _SpringTapButtonState extends State<SpringTapButton> {
  bool _pressed = false;

  void _setPressed(bool value) {
    if (_pressed == value) return;
    setState(() => _pressed = value);
  }

  void _handleTap() {
    if (widget.enableHaptic) {
      unawaited(HapticFeedback.selectionClick());
    }
    widget.onTap?.call();
  }

  @override
  Widget build(BuildContext context) {
    Widget content = Semantics(
      button: true,
      enabled: widget.onTap != null,
      label: widget.semanticLabel ?? widget.tooltip,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: widget.onTap == null ? null : (_) => _setPressed(true),
        onTapUp: widget.onTap == null ? null : (_) => _setPressed(false),
        onTapCancel: () => _setPressed(false),
        onTap: widget.onTap == null ? null : _handleTap,
        child: AnimatedScale(
          scale: _pressed ? widget.pressedScale : 1.0,
          duration: _pressed
              ? const Duration(milliseconds: 90)
              : const Duration(milliseconds: 220),
          curve: _pressed ? Curves.easeOut : Curves.easeOutBack,
          child: widget.child,
        ),
      ),
    );
    if (widget.tooltip != null && widget.tooltip!.isNotEmpty) {
      content = Tooltip(message: widget.tooltip!, child: content);
    }
    return content;
  }
}

/// Frosted translucent glass container inspired by Apple Liquid Glass.
class FrostedGlassPill extends StatelessWidget {
  const FrostedGlassPill({
    super.key,
    required this.child,
    this.borderRadius = 999,
    this.padding = EdgeInsets.zero,
    this.blurSigma = 16,
    this.tintColor,
    this.borderColor,
    this.width,
    this.height,
  });

  final Widget child;
  final double borderRadius;
  final EdgeInsetsGeometry padding;
  final double blurSigma;
  final Color? tintColor;
  final Color? borderColor;
  final double? width;
  final double? height;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(borderRadius);
    final useBlur = blurSigma > 0.01;
    final baseColor =
        tintColor ??
        (useBlur ? const Color(0x5C161922) : const Color(0xCC141821));

    Widget surface = Container(
      width: width,
      height: height,
      padding: padding,
      decoration: BoxDecoration(
        borderRadius: radius,
        gradient: useBlur
            ? const LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  Color(0x2EFFFFFF),
                  Color(0x0AFFFFFF),
                  Color(0x04FFFFFF),
                ],
                stops: [0.0, 0.45, 1.0],
              )
            : null,
        border: Border.all(
          color: borderColor ?? const Color(0x4AFFFFFF),
          width: 0.9,
        ),
      ),
      child: child,
    );

    surface = DecoratedBox(
      decoration: BoxDecoration(borderRadius: radius, color: baseColor),
      child: surface,
    );

    final glass = ClipRRect(
      borderRadius: radius,
      child: useBlur
          ? BackdropFilter(
              filter: ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
              child: surface,
            )
          : surface,
    );

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: const [
          BoxShadow(
            color: Color(0x38000000),
            blurRadius: 14,
            offset: Offset(0, 5),
          ),
        ],
      ),
      child: glass,
    );
  }
}

/// Morphing play/pause icon that smoothly animates between play and pause,
/// and cross-fades to a replay icon on completion.
class MorphPlayPauseIcon extends StatefulWidget {
  const MorphPlayPauseIcon({
    super.key,
    required this.isPlaying,
    required this.isCompleted,
    this.size = 24,
    this.color = Colors.white,
  });

  final bool isPlaying;
  final bool isCompleted;
  final double size;
  final Color color;

  @override
  State<MorphPlayPauseIcon> createState() => _MorphPlayPauseIconState();
}

class _MorphPlayPauseIconState extends State<MorphPlayPauseIcon>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 220),
    value: widget.isPlaying ? 1.0 : 0.0,
  );
  late final CurvedAnimation _curved = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeInOutCubic,
  );

  @override
  void didUpdateWidget(covariant MorphPlayPauseIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isPlaying != oldWidget.isPlaying) {
      if (widget.isPlaying) {
        _controller.forward();
      } else {
        _controller.reverse();
      }
    }
  }

  @override
  void dispose() {
    _curved.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 200),
      transitionBuilder: (child, animation) => ScaleTransition(
        scale: CurvedAnimation(parent: animation, curve: Curves.easeOutBack),
        child: FadeTransition(opacity: animation, child: child),
      ),
      child: widget.isCompleted
          ? Icon(
              Icons.replay_rounded,
              key: const ValueKey('replay'),
              size: widget.size,
              color: widget.color,
            )
          : AnimatedIcon(
              key: const ValueKey('play_pause'),
              icon: AnimatedIcons.play_pause,
              progress: _curved,
              size: widget.size,
              color: widget.color,
            ),
    );
  }
}

/// Animated skip button with rotational kick and expanding ring pulse.
class AnimatedSkipButton extends StatefulWidget {
  const AnimatedSkipButton({
    super.key,
    required this.forward,
    required this.seconds,
    required this.onTap,
    required this.builder,
    this.tooltip,
  });

  final bool forward;
  final int seconds;
  final VoidCallback onTap;
  final Widget Function(BuildContext context, double kickValue) builder;
  final String? tooltip;

  @override
  State<AnimatedSkipButton> createState() => _AnimatedSkipButtonState();
}

class _AnimatedSkipButtonState extends State<AnimatedSkipButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _kick = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 400),
  );

  void _trigger() {
    _kick.forward(from: 0.0);
    widget.onTap();
  }

  @override
  void dispose() {
    _kick.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SpringTapButton(
      tooltip: widget.tooltip,
      semanticLabel:
          widget.tooltip ??
          '${widget.forward ? 'Forward' : 'Rewind'} ${widget.seconds}s',
      onTap: _trigger,
      child: AnimatedBuilder(
        animation: _kick,
        builder: (context, _) {
          final t = _kick.value;
          final angle = t == 0
              ? 0.0
              : math.sin(t * math.pi) * (widget.forward ? 0.42 : -0.42);
          final pulseOpacity = t == 0 ? 0.0 : (1.0 - t).clamp(0.0, 1.0) * 0.45;
          final pulseScale = 1.0 + 0.35 * Curves.easeOutCubic.transform(t);
          return Stack(
            clipBehavior: Clip.none,
            alignment: Alignment.center,
            children: [
              if (pulseOpacity > 0.01)
                IgnorePointer(
                  child: Transform.scale(
                    scale: pulseScale,
                    child: Opacity(
                      opacity: pulseOpacity,
                      child: Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: Colors.white, width: 1.4),
                        ),
                      ),
                    ),
                  ),
                ),
              Transform.rotate(angle: angle, child: widget.builder(context, t)),
            ],
          );
        },
      ),
    );
  }
}
