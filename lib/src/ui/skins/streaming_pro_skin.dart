import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../../controller.dart';
import '../atoms/player_actions.dart';
import '../atoms/player_motion.dart';
import '../atoms/player_seek_bar.dart';
import '../tokens/player_theme.dart';
import 'modern_skin.dart';
import 'ui_delegate.dart';

/// Compact, icon-only YouTube / Bilibili inspired modern streaming player skin.
class StreamingProUIDelegate extends BrightonVideoUiDelegate {
  StreamingProUIDelegate({
    this.title,
    this.theme = BrightonPlayerTheme.streamingPro,
    Color? accentColor,
    this.qualityLabel,
    this.onQualityTap,
    this.onNextVideo,
    this.onBack,
    this.onCast,
    this.onSettings,
    this.trailingActions = const [],
    this.speedOptions = const [0.75, 1.0, 1.25, 1.5, 2.0],
    this.seekStep = const Duration(seconds: 10),
    this.chapterFractions = const [],
    this.enableLockScreen = true,
    this.errorTitle = '视频加载失败',
    this.retryLabel = '点击重试',
    this.errorBuilder,
  }) : assert(speedOptions.isNotEmpty, 'speedOptions must not be empty'),
       accentColor = accentColor ?? theme.accentColor;

  final String? title;
  final BrightonPlayerTheme theme;
  final Color accentColor;
  final String? qualityLabel;
  final VoidCallback? onQualityTap;
  final VoidCallback? onNextVideo;
  final VoidCallback? onBack;
  final VoidCallback? onCast;
  final VoidCallback? onSettings;
  final List<Widget> trailingActions;
  final List<double> speedOptions;
  final Duration seekStep;
  final List<double> chapterFractions;
  final bool enableLockScreen;
  final String errorTitle;
  final String retryLabel;
  final BrightonVideoErrorBuilder? errorBuilder;

  final ValueNotifier<bool> _locked = ValueNotifier<bool>(false);

  /// Whether the controls are currently locked to prevent accidental touches.
  bool get isLocked => _locked.value;

  @override
  bool get isControlsLocked => _locked.value;

  @override
  ValueListenable<bool> get controlsLockedListenable => _locked;

  /// Programmatically lock or unlock the screen chrome.
  void setLocked(bool locked) {
    if (_locked.value != locked) _locked.value = locked;
  }

  @override
  Widget buildBackground(BuildContext context, bool showControls) {
    return ValueListenableBuilder<bool>(
      valueListenable: _locked,
      builder: (context, locked, _) {
        final visible = showControls && !locked;
        return IgnorePointer(
          child: AnimatedOpacity(
            opacity: visible ? 1.0 : 0.0,
            duration: const Duration(milliseconds: 240),
            curve: Curves.easeOutCubic,
            child: const ColoredBox(color: Color(0x36000000)),
          ),
        );
      },
    );
  }

  @override
  Widget buildTopBar(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
  ) {
    return ValueListenableBuilder<bool>(
      valueListenable: _locked,
      builder: (context, locked, _) {
        return LayoutBuilder(
          builder: (context, constraints) {
            final compact = isPortraitPlayerLayout(constraints, context);
            final insets = controller.isFullscreen
                ? MediaQuery.viewPaddingOf(context)
                : EdgeInsets.zero;
            final backHandler =
                onBack ??
                (controller.isFullscreen ? controller.exitFullscreen : null);
            final hasTitle = title != null && title!.trim().isNotEmpty;
            final hasRight =
                onCast != null ||
                onSettings != null ||
                trailingActions.isNotEmpty;
            if (backHandler == null && !hasRight && !hasTitle) {
              return const SizedBox.shrink();
            }

            final btnSize = theme.topButtonSize;
            return Align(
              alignment: Alignment.topCenter,
              child: AnimatedChromeReveal(
                visible: showControls && !locked,
                slideOffset: const Offset(0, -0.3),
                hiddenScale: 0.98,
                child: Container(
                  padding: EdgeInsets.fromLTRB(
                    insets.left + (compact ? 8 : 12),
                    insets.top + (compact ? 6 : 8),
                    insets.right + (compact ? 8 : 12),
                    compact ? 10 : 14,
                  ),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Color(0xB3000000), Color(0x00000000)],
                    ),
                  ),
                  child: Row(
                    children: [
                      if (backHandler != null)
                        SpringTapButton(
                          semanticLabel: MaterialLocalizations.of(
                            context,
                          ).backButtonTooltip,
                          onTap: backHandler,
                          child: SizedBox(
                            width: btnSize,
                            height: btnSize,
                            child: Center(
                              child: Icon(
                                Icons.arrow_back_rounded,
                                color: theme.iconColor,
                                size: 19,
                              ),
                            ),
                          ),
                        ),
                      if (hasTitle)
                        Expanded(
                          child: Padding(
                            padding: EdgeInsetsDirectional.only(
                              start: backHandler != null ? 8 : 4,
                              end: 8,
                            ),
                            child: Text(
                              title!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: theme.iconColor,
                                fontSize: compact ? 13 : 14,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        )
                      else
                        const Spacer(),
                      if (onCast != null && !compact)
                        SpringTapButton(
                          onTap: onCast,
                          child: SizedBox(
                            width: btnSize,
                            height: btnSize,
                            child: Center(
                              child: Icon(
                                Icons.cast_rounded,
                                color: theme.iconColor,
                                size: 18,
                              ),
                            ),
                          ),
                        ),
                      if (onSettings != null)
                        SpringTapButton(
                          onTap: onSettings,
                          child: SizedBox(
                            width: btnSize,
                            height: btnSize,
                            child: Center(
                              child: Icon(
                                Icons.settings_outlined,
                                color: theme.iconColor,
                                size: 18,
                              ),
                            ),
                          ),
                        ),
                      ...trailingActions,
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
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

    return ValueListenableBuilder<bool>(
      valueListenable: _locked,
      builder: (context, locked, _) {
        return LayoutBuilder(
          builder: (context, constraints) {
            final compact = isPortraitPlayerLayout(constraints, context);
            final insets = controller.isFullscreen
                ? MediaQuery.viewPaddingOf(context)
                : EdgeInsets.zero;
            final isPlaying =
                controller.isPlayRequested && !controller.isCompleted;
            final showCenterButtons =
                !locked && !isScrubbing && (showControls || !isPlaying);
            final showLockButton =
                enableLockScreen && (!compact || locked) && showControls;
            final mainSize = compact
                ? theme.compactCenterPlaySize
                : theme.centerPlaySize;
            final skipSize = theme.centerSkipSize;
            final stepSeconds = seekStep.inSeconds;

            return Stack(
              fit: StackFit.expand,
              children: [
                if (enableLockScreen)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: EdgeInsets.only(left: insets.left + 12),
                      child: AnimatedChromeReveal(
                        visible: showLockButton,
                        slideOffset: const Offset(-0.4, 0),
                        hiddenScale: 0.85,
                        child: SpringTapButton(
                          onTap: () {
                            _locked.value = !locked;
                            restartControls();
                          },
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 200),
                            curve: Curves.easeOutCubic,
                            width: 34,
                            height: 34,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: locked
                                  ? accentColor.withValues(alpha: 0.85)
                                  : const Color(0x8814161B),
                              border: Border.all(
                                color: locked
                                    ? Colors.white.withValues(alpha: 0.7)
                                    : const Color(0x33FFFFFF),
                                width: 0.9,
                              ),
                              boxShadow: const [
                                BoxShadow(color: Colors.black38, blurRadius: 8),
                              ],
                            ),
                            child: Center(
                              child: AnimatedSwitcher(
                                duration: const Duration(milliseconds: 200),
                                transitionBuilder: (child, animation) =>
                                    ScaleTransition(
                                      scale: CurvedAnimation(
                                        parent: animation,
                                        curve: Curves.easeOutBack,
                                      ),
                                      child: child,
                                    ),
                                child: Icon(
                                  locked
                                      ? Icons.lock_rounded
                                      : Icons.lock_open_rounded,
                                  key: ValueKey(locked),
                                  color: theme.iconColor,
                                  size: 16,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                Center(
                  child: AnimatedChromeReveal(
                    visible: showCenterButtons,
                    hiddenScale: 0.84,
                    duration: const Duration(milliseconds: 220),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (!compact) ...[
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
                            builder: (context, _) => Container(
                              width: skipSize,
                              height: skipSize,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: const Color(0x8014161B),
                                border: Border.all(
                                  color: const Color(0x2EFFFFFF),
                                ),
                              ),
                              child: Center(
                                child: Icon(
                                  skipIconForSeconds(
                                    forward: false,
                                    seconds: stepSeconds,
                                  ),
                                  color: theme.iconColor,
                                  size: 19,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 20),
                        ],
                        SpringTapButton(
                          onTap: () => unawaited(
                            BrightonPlayerActions.togglePlayPause(
                              controller,
                              onAfterToggle: restartControls,
                            ),
                          ),
                          child: Container(
                            width: mainSize,
                            height: mainSize,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: const Color(0x9914161B),
                              border: Border.all(
                                color: const Color(0x40FFFFFF),
                                width: 1.0,
                              ),
                              boxShadow: const [
                                BoxShadow(
                                  color: Colors.black38,
                                  blurRadius: 12,
                                ),
                              ],
                            ),
                            child: Center(
                              child: MorphPlayPauseIcon(
                                isPlaying: isPlaying,
                                isCompleted: controller.isCompleted,
                                size: compact ? 21 : 25,
                                color: theme.iconColor,
                              ),
                            ),
                          ),
                        ),
                        if (!compact) ...[
                          const SizedBox(width: 20),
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
                            builder: (context, _) => Container(
                              width: skipSize,
                              height: skipSize,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: const Color(0x8014161B),
                                border: Border.all(
                                  color: const Color(0x2EFFFFFF),
                                ),
                              ),
                              child: Center(
                                child: Icon(
                                  skipIconForSeconds(
                                    forward: true,
                                    seconds: stepSeconds,
                                  ),
                                  color: theme.iconColor,
                                  size: 19,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            );
          },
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
    final isPlaying = controller.isPlayRequested && !controller.isCompleted;
    final hasQuality =
        onQualityTap != null ||
        (qualityLabel != null && qualityLabel!.trim().isNotEmpty);

    return ValueListenableBuilder<bool>(
      valueListenable: _locked,
      builder: (context, locked, _) {
        return LayoutBuilder(
          builder: (context, constraints) {
            final compact = isPortraitPlayerLayout(constraints, context);
            final insets = controller.isFullscreen
                ? MediaQuery.viewPaddingOf(context)
                : EdgeInsets.zero;
            final btnSize = theme.bottomButtonSize;

            return Align(
              alignment: Alignment.bottomCenter,
              child: AnimatedChromeReveal(
                visible: showControls && !locked,
                slideOffset: const Offset(0, 0.3),
                hiddenScale: 0.98,
                child: Container(
                  padding: EdgeInsets.fromLTRB(
                    insets.left + (compact ? 10 : 14),
                    10,
                    insets.right + (compact ? 10 : 14),
                    insets.bottom + (compact ? 6 : 8),
                  ),
                  decoration: const BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.bottomCenter,
                      end: Alignment.topCenter,
                      colors: [Color(0xCC000000), Color(0x00000000)],
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (!controller.isLive)
                        InteractivePlayerSeekBar(
                          position: position,
                          duration: controller.duration,
                          buffered: controller.bufferedDuration,
                          onSeek: onSeek,
                          activeColor: accentColor,
                          thumbColor: accentColor,
                          trackHeight: compact ? 2.8 : theme.barHeight,
                          draggingTrackHeight: theme.draggingBarHeight,
                          thumbRadius: compact ? 4.8 : theme.thumbRadius,
                          draggingThumbRadius: theme.draggingThumbRadius,
                          touchHeight: compact ? 18.0 : 20.0,
                          showPreviewBubble: false,
                          chapterFractions: chapterFractions,
                        ),
                      Row(
                        children: [
                          SpringTapButton(
                            semanticLabel: isPlaying ? 'Pause' : 'Play',
                            onTap: () => unawaited(
                              BrightonPlayerActions.togglePlayPause(controller),
                            ),
                            child: SizedBox(
                              width: btnSize,
                              height: btnSize,
                              child: Center(
                                child: MorphPlayPauseIcon(
                                  isPlaying: isPlaying,
                                  isCompleted: controller.isCompleted,
                                  size: compact ? 18 : 19,
                                  color: theme.iconColor,
                                ),
                              ),
                            ),
                          ),
                          if (!compact && onNextVideo != null)
                            SpringTapButton(
                              semanticLabel: 'Next video',
                              onTap: onNextVideo,
                              child: SizedBox(
                                width: btnSize,
                                height: btnSize,
                                child: Center(
                                  child: Icon(
                                    Icons.skip_next_rounded,
                                    color: theme.iconColor,
                                    size: 19,
                                  ),
                                ),
                              ),
                            ),
                          if (controller.isLive) ...[
                            const SizedBox(width: 6),
                            const _ProLiveBadge(),
                            const Spacer(),
                          ] else ...[
                            const SizedBox(width: 4),
                            Expanded(
                              child: Text(
                                '${formatPlayerDuration(position)} / ${formatPlayerDuration(controller.duration)}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: theme.iconColor.withValues(
                                    alpha: 0.88,
                                  ),
                                  fontSize: compact ? 10.5 : 11.5,
                                  fontWeight: FontWeight.w500,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ),
                          ],
                          PlayerSpeedButton(
                            controller: controller,
                            speedOptions: speedOptions,
                            activeColor: accentColor,
                            size: btnSize,
                            color: theme.iconColor,
                          ),
                          if (hasQuality)
                            SpringTapButton(
                              semanticLabel:
                                  qualityLabel != null &&
                                      qualityLabel!.trim().isNotEmpty
                                  ? 'Quality ${qualityLabel!.trim()}'
                                  : 'Select video quality',
                              onTap: onQualityTap,
                              child: ConstrainedBox(
                                constraints: BoxConstraints(
                                  minWidth: btnSize,
                                  minHeight: btnSize,
                                  maxHeight: btnSize,
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                  ),
                                  child: Center(
                                    widthFactor: 1.0,
                                    child:
                                        qualityLabel != null &&
                                            qualityLabel!.trim().isNotEmpty
                                        ? Text(
                                            qualityLabel!.trim(),
                                            maxLines: 1,
                                            style: TextStyle(
                                              color: theme.iconColor,
                                              fontSize: 11,
                                              fontWeight: FontWeight.w700,
                                            ),
                                          )
                                        : Icon(
                                            Icons.high_quality_rounded,
                                            color: theme.iconColor,
                                            size: 18,
                                          ),
                                  ),
                                ),
                              ),
                            ),
                          PlayerMuteButton(
                            controller: controller,
                            size: btnSize,
                            color: theme.iconColor,
                          ),
                          PlayerFullscreenButton(
                            controller: controller,
                            size: btnSize,
                            color: theme.iconColor,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget buildLoading(BuildContext context) => Center(
    child: SizedBox(
      width: 24,
      height: 24,
      child: CircularProgressIndicator(color: accentColor, strokeWidth: 2.2),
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
      color: const Color(0xFF0E1014),
      width: double.infinity,
      height: double.infinity,
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.error_outline_rounded, color: accentColor, size: 28),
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
            child: Container(
              height: 36,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                color: accentColor,
                borderRadius: BorderRadius.circular(999),
              ),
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

class _ProLiveBadge extends StatelessWidget {
  const _ProLiveBadge();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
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
          SizedBox(width: 4),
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

typedef BrightonStreamingProUiDelegate = StreamingProUIDelegate;
