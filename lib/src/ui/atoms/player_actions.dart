import 'dart:async';

import 'package:flutter/material.dart';

import '../../controller.dart';
import '../../core/playback_source_uri.dart';
import 'player_motion.dart';

/// Shared playback action helpers reused across all built-in and custom skins.
abstract final class BrightonPlayerActions {
  /// Returns the next speed in [speedOptions] after [current], wrapping around.
  static double nextSpeed(double current, List<double> speedOptions) {
    final index = speedOptions.indexWhere((s) => (s - current).abs() < 0.01);
    if (index < 0 || index == speedOptions.length - 1) {
      return speedOptions.first;
    }
    return speedOptions[index + 1];
  }

  /// Cycles [controller.playbackSpeed] through [speedOptions].
  static Future<void> cycleSpeed(
    BrightonVideoController controller,
    List<double> speedOptions,
  ) => controller.setPlaybackSpeed(
    nextSpeed(controller.playbackSpeed, speedOptions),
  );

  /// Seeks [controller] relative to its current position, clamped to duration.
  static Future<void> seekRelative(
    BrightonVideoController controller,
    Duration delta, {
    VoidCallback? onAfterSeek,
  }) {
    final target = clampPlaybackSeek(
      controller.position + delta,
      controller.duration,
    );
    final task = controller.seekTo(target);
    onAfterSeek?.call();
    return task;
  }

  /// Toggles play/pause on [controller], automatically replaying if completed.
  static Future<void> togglePlayPause(
    BrightonVideoController controller, {
    VoidCallback? onAfterToggle,
  }) async {
    final isPlaying = controller.isPlayRequested && !controller.isCompleted;
    if (isPlaying) {
      await controller.pause();
    } else {
      await controller.play();
    }
    onAfterToggle?.call();
  }
}

/// Shared poster renderer used across all skins.
class PlayerPosterView extends StatelessWidget {
  const PlayerPosterView({
    super.key,
    required this.posterUrl,
    required this.fit,
  });

  final String? posterUrl;
  final BoxFit fit;

  @override
  Widget build(BuildContext context) {
    final url = posterUrl;
    return SizedBox.expand(
      child: url == null || url.isEmpty
          ? const ColoredBox(color: Colors.black)
          : Image.network(
              url,
              fit: fit,
              gaplessPlayback: true,
              loadingBuilder: (context, child, loadingProgress) {
                if (loadingProgress == null) return child;
                return const ColoredBox(color: Colors.black);
              },
              errorBuilder: (context, error, stackTrace) =>
                  const ColoredBox(color: Colors.black),
            ),
    );
  }
}

/// Reusable icon-only mute toggle button with spring scale transition.
class PlayerMuteButton extends StatelessWidget {
  const PlayerMuteButton({
    super.key,
    required this.controller,
    this.size = 28,
    this.iconSize = 17,
    this.color = Colors.white,
    this.wrapper,
  });

  final BrightonVideoController controller;
  final double size;
  final double iconSize;
  final Color color;
  final Widget Function(Widget child)? wrapper;

  @override
  Widget build(BuildContext context) {
    final icon = AnimatedSwitcher(
      duration: const Duration(milliseconds: 170),
      transitionBuilder: (child, animation) => ScaleTransition(
        scale: CurvedAnimation(parent: animation, curve: Curves.easeOutBack),
        child: FadeTransition(opacity: animation, child: child),
      ),
      child: Icon(
        controller.isMuted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
        key: ValueKey(controller.isMuted),
        color: color,
        size: iconSize,
      ),
    );
    final inner = SizedBox(
      width: size,
      height: size,
      child: Center(child: icon),
    );
    return SpringTapButton(
      semanticLabel: controller.isMuted ? 'Unmute' : 'Mute',
      onTap: () => unawaited(controller.toggleMute()),
      child: wrapper?.call(inner) ?? inner,
    );
  }
}

/// Reusable icon-only speed cycle button with active indicator dot.
class PlayerSpeedButton extends StatelessWidget {
  const PlayerSpeedButton({
    super.key,
    required this.controller,
    required this.speedOptions,
    required this.activeColor,
    this.size = 28,
    this.iconSize = 17,
    this.color = Colors.white,
  });

  final BrightonVideoController controller;
  final List<double> speedOptions;
  final Color activeColor;
  final double size;
  final double iconSize;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final boosted = (controller.playbackSpeed - 1.0).abs() > 0.01;
    final label = formatPlaybackSpeed(controller.playbackSpeed);
    return SpringTapButton(
      semanticLabel: 'Playback speed $label',
      onTap: () =>
          unawaited(BrightonPlayerActions.cycleSpeed(controller, speedOptions)),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minWidth: size + 8,
          minHeight: size,
          maxHeight: size,
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Center(
            widthFactor: 1.0,
            child: Text(
              label,
              maxLines: 1,
              style: TextStyle(
                color: boosted ? activeColor : color,
                fontSize: (iconSize * 0.68).clamp(10.5, 13.0),
                fontWeight: FontWeight.w700,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Reusable icon-only fullscreen toggle button.
class PlayerFullscreenButton extends StatelessWidget {
  const PlayerFullscreenButton({
    super.key,
    required this.controller,
    this.size = 28,
    this.iconSize = 18,
    this.color = Colors.white,
  });

  final BrightonVideoController controller;
  final double size;
  final double iconSize;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return SpringTapButton(
      semanticLabel: controller.isFullscreen
          ? 'Exit fullscreen'
          : 'Enter fullscreen',
      onTap: controller.toggleFullscreen,
      child: SizedBox(
        width: size,
        height: size,
        child: Center(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 170),
            child: Icon(
              controller.isFullscreen
                  ? Icons.fullscreen_exit_rounded
                  : Icons.fullscreen_rounded,
              key: ValueKey(controller.isFullscreen),
              color: color,
              size: iconSize,
            ),
          ),
        ),
      ),
    );
  }
}

/// Reusable icon-only video scaling mode button (`contain` -> `cover` -> `fill`).
class PlayerAspectFitButton extends StatelessWidget {
  const PlayerAspectFitButton({
    super.key,
    required this.controller,
    this.size = 28,
    this.iconSize = 17,
    this.color = Colors.white,
    this.activeColor,
    this.modes = const [BoxFit.contain, BoxFit.cover, BoxFit.fill],
  });

  final BrightonVideoController controller;
  final double size;
  final double iconSize;
  final Color color;
  final Color? activeColor;
  final List<BoxFit> modes;

  IconData _iconFor(BoxFit fit) => switch (fit) {
    BoxFit.cover => Icons.crop_free_rounded,
    BoxFit.fill => Icons.aspect_ratio_rounded,
    _ => Icons.fit_screen_rounded,
  };

  @override
  Widget build(BuildContext context) {
    final fit = controller.videoFit;
    final highlighted = fit != BoxFit.contain && activeColor != null;
    return SpringTapButton(
      semanticLabel: 'Video fit: ${fit.name}',
      onTap: () => controller.cycleVideoFit(modes),
      child: SizedBox(
        width: size,
        height: size,
        child: Center(
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 170),
            transitionBuilder: (child, animation) => ScaleTransition(
              scale: CurvedAnimation(
                parent: animation,
                curve: Curves.easeOutBack,
              ),
              child: FadeTransition(opacity: animation, child: child),
            ),
            child: Icon(
              _iconFor(fit),
              key: ValueKey(fit),
              color: highlighted ? activeColor : color,
              size: iconSize,
            ),
          ),
        ),
      ),
    );
  }
}
