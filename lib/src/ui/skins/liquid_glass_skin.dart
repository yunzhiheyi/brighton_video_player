import 'dart:async';

import 'package:flutter/material.dart';

import '../../controller.dart';
import '../atoms/player_actions.dart';
import '../atoms/player_motion.dart';
import '../atoms/player_seek_bar.dart';
import '../tokens/player_theme.dart';
import 'modern_skin.dart';
import 'ui_delegate.dart';

/// Compact, icon-only Apple Liquid Glass / Floating Pill built-in player skin.
class LiquidGlassUIDelegate extends BrightonVideoUiDelegate {
  LiquidGlassUIDelegate({
    this.title,
    this.theme = BrightonPlayerTheme.liquidGlass,
    this.onBack,
    this.onPip,
    this.trailingActions = const [],
    this.speedOptions = const [0.75, 1.0, 1.25, 1.5, 2.0],
    this.seekStep = const Duration(seconds: 10),
    double? blurSigma,
    this.showSkipInPortrait = false,
    this.errorTitle = '视频加载失败',
    this.retryLabel = '点击重试',
    this.errorBuilder,
  }) : assert(speedOptions.isNotEmpty, 'speedOptions must not be empty'),
       blurSigma = blurSigma ?? theme.effectiveBlurSigma;

  final String? title;
  final BrightonPlayerTheme theme;
  final VoidCallback? onBack;
  final VoidCallback? onPip;
  final List<Widget> trailingActions;
  final List<double> speedOptions;
  final Duration seekStep;
  final double blurSigma;
  final bool showSkipInPortrait;
  final String errorTitle;
  final String retryLabel;
  final BrightonVideoErrorBuilder? errorBuilder;

  @override
  Widget buildBackground(BuildContext context, bool showControls) {
    return IgnorePointer(
      child: AnimatedOpacity(
        opacity: showControls ? 1.0 : 0.0,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
        child: const DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              radius: 1.15,
              colors: [Color(0x14000000), Color(0x3D000000)],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget buildTopBar(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
  ) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = isPortraitPlayerLayout(constraints, context);
        final insets = controller.isFullscreen
            ? MediaQuery.viewPaddingOf(context)
            : EdgeInsets.zero;
        final backHandler =
            onBack ??
            (controller.isFullscreen ? controller.exitFullscreen : null);
        final btnSize = theme.topButtonSize;

        return Align(
          alignment: Alignment.topCenter,
          child: AnimatedChromeReveal(
            visible: showControls,
            slideOffset: const Offset(0, -0.35),
            hiddenScale: 0.94,
            child: Padding(
              padding: EdgeInsets.only(
                top: insets.top + (compact ? 10.0 : 12.0),
                left: insets.left + (compact ? 12.0 : 16.0),
                right: insets.right + (compact ? 12.0 : 16.0),
              ),
              child: Row(
                children: [
                  if (backHandler != null)
                    SpringTapButton(
                      semanticLabel: MaterialLocalizations.of(
                        context,
                      ).backButtonTooltip,
                      onTap: backHandler,
                      child: FrostedGlassPill(
                        blurSigma: blurSigma,
                        width: btnSize,
                        height: btnSize,
                        child: Center(
                          child: Icon(
                            Icons.chevron_left_rounded,
                            color: theme.iconColor,
                            size: 20,
                          ),
                        ),
                      ),
                    ),
                  if (title != null && title!.trim().isNotEmpty)
                    Expanded(
                      child: Padding(
                        padding: EdgeInsetsDirectional.only(
                          start: backHandler != null ? 10 : 0,
                          end: 10,
                        ),
                        child: Text(
                          title!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: theme.iconColor,
                            fontSize: compact ? 13 : 14,
                            fontWeight: FontWeight.w600,
                            shadows: const [
                              Shadow(color: Colors.black54, blurRadius: 4),
                            ],
                          ),
                        ),
                      ),
                    )
                  else
                    const Spacer(),
                  _buildTopRightPills(
                    controller: controller,
                    compact: compact,
                    btnSize: btnSize,
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildTopRightPills({
    required BrightonVideoController controller,
    required bool compact,
    required double btnSize,
  }) {
    final showDualPill =
        !compact && (onPip != null || trailingActions.isNotEmpty);
    if (!showDualPill) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          PlayerMuteButton(
            controller: controller,
            size: btnSize,
            iconSize: 16,
            color: theme.iconColor,
            wrapper: (child) => FrostedGlassPill(
              blurSigma: blurSigma,
              width: btnSize,
              height: btnSize,
              child: child,
            ),
          ),
          if (trailingActions.isNotEmpty) ...[
            const SizedBox(width: 6),
            ...trailingActions,
          ],
        ],
      );
    }

    return FrostedGlassPill(
      blurSigma: blurSigma,
      height: btnSize,
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          PlayerMuteButton(
            controller: controller,
            size: 28,
            iconSize: 16,
            color: theme.iconColor,
          ),
          if (onPip != null) ...[
            Container(width: 1, height: 14, color: const Color(0x33FFFFFF)),
            SpringTapButton(
              onTap: onPip,
              child: SizedBox(
                width: 28,
                height: 28,
                child: Center(
                  child: Icon(
                    Icons.picture_in_picture_alt_rounded,
                    color: theme.iconColor,
                    size: 15,
                  ),
                ),
              ),
            ),
          ],
          for (final action in trailingActions) ...[
            Container(width: 1, height: 14, color: const Color(0x33FFFFFF)),
            action,
          ],
        ],
      ),
    );
  }

  @override
  Widget buildCenterControl(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
    bool isScrubbing,
    VoidCallback restartControls,
  ) {
    if (controller.isBuffering &&
        controller.isInitialized &&
        controller.isPlayRequested) {
      return IgnorePointer(child: buildLoading(context));
    }
    if (isScrubbing) return const SizedBox.shrink();

    final isPlaying = controller.isPlayRequested && !controller.isCompleted;
    final visible = showControls || !isPlaying;

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = isPortraitPlayerLayout(constraints, context);
        final showSkip = !compact || showSkipInPortrait;
        final mainSize = compact
            ? theme.compactCenterPlaySize
            : theme.centerPlaySize;
        final skipSize = compact
            ? theme.compactCenterSkipSize
            : theme.centerSkipSize;
        final stepSeconds = seekStep.inSeconds;

        return Center(
          child: AnimatedChromeReveal(
            visible: visible,
            hiddenScale: 0.84,
            duration: const Duration(milliseconds: 240),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (showSkip) ...[
                  AnimatedSkipButton(
                    forward: false,
                    seconds: stepSeconds,
                    onTap: () => unawaited(
                      BrightonPlayerActions.seekRelative(
                        controller,
                        -seekStep,
                        onAfterSeek: restartControls,
                      ),
                    ),
                    builder: (context, _) => FrostedGlassPill(
                      blurSigma: blurSigma,
                      width: skipSize,
                      height: skipSize,
                      child: Center(
                        child: Icon(
                          skipIconForSeconds(
                            forward: false,
                            seconds: stepSeconds,
                          ),
                          color: theme.iconColor,
                          size: 18,
                        ),
                      ),
                    ),
                  ),
                  SizedBox(width: compact ? 14 : 20),
                ],
                SpringTapButton(
                  onTap: () => unawaited(
                    BrightonPlayerActions.togglePlayPause(
                      controller,
                      onAfterToggle: restartControls,
                    ),
                  ),
                  child: FrostedGlassPill(
                    blurSigma: blurSigma,
                    width: mainSize,
                    height: mainSize,
                    child: Center(
                      child: MorphPlayPauseIcon(
                        isPlaying: isPlaying,
                        isCompleted: controller.isCompleted,
                        size: compact ? 22 : 24,
                        color: theme.iconColor,
                      ),
                    ),
                  ),
                ),
                if (showSkip) ...[
                  SizedBox(width: compact ? 14 : 20),
                  AnimatedSkipButton(
                    forward: true,
                    seconds: stepSeconds,
                    onTap: () => unawaited(
                      BrightonPlayerActions.seekRelative(
                        controller,
                        seekStep,
                        onAfterSeek: restartControls,
                      ),
                    ),
                    builder: (context, _) => FrostedGlassPill(
                      blurSigma: blurSigma,
                      width: skipSize,
                      height: skipSize,
                      child: Center(
                        child: Icon(
                          skipIconForSeconds(
                            forward: true,
                            seconds: stepSeconds,
                          ),
                          color: theme.iconColor,
                          size: 18,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget buildBottomBar(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
    bool isScrubbing,
    Duration displayPosition,
    ValueChanged<Duration> onSeek,
  ) {
    final position = isScrubbing
        ? displayPosition
        : (controller.hasUnrenderedSeek
              ? (controller.pendingSeekTarget ?? controller.position)
              : controller.position);
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = isPortraitPlayerLayout(constraints, context);
        final insets = controller.isFullscreen
            ? MediaQuery.viewPaddingOf(context)
            : EdgeInsets.zero;
        final horizontalInset =
            (compact ? 12.0 : 22.0) +
            (insets.left > insets.right ? insets.left : insets.right);
        final bottomInset = insets.bottom + (compact ? 10.0 : 14.0);

        return Align(
          alignment: Alignment.bottomCenter,
          child: AnimatedChromeReveal(
            visible: showControls,
            slideOffset: const Offset(0, 0.35),
            hiddenScale: 0.95,
            child: Padding(
              padding: EdgeInsets.only(
                left: horizontalInset,
                right: horizontalInset,
                bottom: bottomInset,
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: compact ? 380 : 600),
                child: FrostedGlassPill(
                  blurSigma: blurSigma,
                  borderRadius: compact ? 18 : 22,
                  padding: compact
                      ? const EdgeInsets.fromLTRB(12, 4, 8, 4)
                      : const EdgeInsets.fromLTRB(14, 4, 10, 4),
                  child: Row(
                    children: [
                      if (controller.isLive) ...[
                        const _LiveStatusBadge(),
                        const Spacer(),
                      ] else ...[
                        Expanded(
                          child: InteractivePlayerSeekBar(
                            position: position,
                            duration: controller.duration,
                            buffered: controller.bufferedDuration,
                            onSeek: onSeek,
                            activeColor: theme.iconColor,
                            thumbColor: theme.iconColor,
                            trackHeight: theme.barHeight,
                            draggingTrackHeight: theme.draggingBarHeight,
                            thumbRadius: theme.thumbRadius,
                            draggingThumbRadius: theme.draggingThumbRadius,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          '${formatPlayerDuration(position)} / ${formatPlayerDuration(controller.duration)}',
                          maxLines: 1,
                          style: TextStyle(
                            color: theme.iconColor.withValues(alpha: 0.88),
                            fontSize: 10.5,
                            fontWeight: FontWeight.w500,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                      const SizedBox(width: 6),
                      PlayerSpeedButton(
                        controller: controller,
                        speedOptions: speedOptions,
                        activeColor: theme.accentColor,
                        size: theme.bottomButtonSize,
                        color: theme.iconColor,
                      ),
                      const SizedBox(width: 2),
                      PlayerFullscreenButton(
                        controller: controller,
                        size: theme.bottomButtonSize,
                        color: theme.iconColor,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget buildLoading(BuildContext context) => Center(
    child: FrostedGlassPill(
      blurSigma: blurSigma,
      width: 42,
      height: 42,
      child: Center(
        child: SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(
            color: theme.iconColor,
            strokeWidth: 2.0,
          ),
        ),
      ),
    ),
  );

  @override
  Widget buildError(
    BuildContext context,
    String errorMsg,
    VoidCallback onRetry,
  ) {
    final custom = errorBuilder;
    if (custom != null) return custom(context, errorMsg, onRetry);
    return Container(
      color: Colors.black,
      width: double.infinity,
      height: double.infinity,
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(
            Icons.error_outline_rounded,
            color: Colors.white54,
            size: 28,
          ),
          const SizedBox(height: 10),
          Text(
            errorTitle,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 14,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (errorMsg.trim().isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              errorMsg,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white54, fontSize: 12),
            ),
          ],
          const SizedBox(height: 14),
          SpringTapButton(
            tooltip: retryLabel,
            semanticLabel: retryLabel,
            onTap: onRetry,
            child: FrostedGlassPill(
              blurSigma: blurSigma,
              height: 36,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.refresh_rounded, color: theme.iconColor, size: 17),
                  const SizedBox(width: 6),
                  Text(
                    retryLabel,
                    style: TextStyle(
                      color: theme.iconColor,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget buildPoster(BuildContext context, String? posterUrl, BoxFit fit) =>
      PlayerPosterView(posterUrl: posterUrl, fit: fit);
}

class _LiveStatusBadge extends StatelessWidget {
  const _LiveStatusBadge();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: const Color(0x33EF4444),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: const Color(0x88EF4444), width: 0.8),
      ),
      child: const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              color: Color(0xFFEF4444),
              shape: BoxShape.circle,
            ),
            child: SizedBox(width: 6, height: 6),
          ),
          SizedBox(width: 5),
          Text(
            'LIVE',
            style: TextStyle(
              color: Colors.white,
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.6,
            ),
          ),
        ],
      ),
    );
  }
}

typedef BrightonLiquidGlassUiDelegate = LiquidGlassUIDelegate;
