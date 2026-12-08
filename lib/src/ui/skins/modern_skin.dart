import 'package:flutter/material.dart';

import '../../controller.dart';
import '../atoms/player_actions.dart';
import '../atoms/player_motion.dart';
import '../atoms/player_seek_bar.dart';
import 'ui_delegate.dart';

typedef BrightonVideoErrorBuilder =
    Widget Function(BuildContext context, String message, VoidCallback retry);

/// Compact, icon-only default player skin.
class ModernUIDelegate extends BrightonVideoUiDelegate {
  static const _inlineIconSize = 16.0;
  static const _fullscreenIconSize = 19.0;
  static const _toolbarHeight = 46.0;
  static const _landscapeEdgeInset = 2.0;

  ModernUIDelegate({
    this.errorTitle = '视频加载失败',
    this.retryLabel = '点击重试',
    this.errorBuilder,
  });

  final String errorTitle;
  final String retryLabel;
  final BrightonVideoErrorBuilder? errorBuilder;

  @override
  Widget buildBackground(BuildContext context, bool showControls) {
    return IgnorePointer(
      child: AnimatedOpacity(
        opacity: showControls ? 0.5 : 0.0,
        duration: const Duration(milliseconds: 300),
        child: Container(color: Colors.black45),
      ),
    );
  }

  @override
  Widget buildTopBar(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
  ) {
    if (!controller.isFullscreen ||
        MediaQuery.orientationOf(context) != Orientation.landscape) {
      return const SizedBox.shrink();
    }

    final insets = MediaQuery.viewPaddingOf(context);
    final start = Directionality.of(context) == TextDirection.ltr
        ? insets.left
        : insets.right;
    return AnimatedPositionedDirectional(
      duration: const Duration(milliseconds: 250),
      top: showControls ? insets.top + 2 : -kMinInteractiveDimension,
      start: start + _landscapeEdgeInset,
      width: kMinInteractiveDimension,
      height: kMinInteractiveDimension,
      child: IconButton(
        color: Colors.white,
        iconSize: _fullscreenIconSize,
        alignment: Alignment.center,
        padding: EdgeInsets.zero,
        icon: const BackButtonIcon(),
        tooltip: MaterialLocalizations.of(context).backButtonTooltip,
        onPressed: controller.exitFullscreen,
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
    if (isScrubbing ||
        (controller.isPlayRequested && !controller.isCompleted)) {
      return const SizedBox.shrink();
    }

    return IgnorePointer(
      ignoring: !showControls,
      child: AnimatedOpacity(
        opacity: showControls ? 1.0 : 0.0,
        duration: const Duration(milliseconds: 200),
        child: Center(
          child: GestureDetector(
            onTap: () async {
              await controller.play();
              restartControls();
            },
            child: ClipOval(
              child: Material(
                color: Colors.black54,
                child: SizedBox.square(
                  dimension: controller.isFullscreen ? 46 : 40,
                  child: Icon(
                    Icons.play_arrow,
                    size: controller.isFullscreen ? 24 : 20,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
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
    final canPause = controller.isPlayRequested && !controller.isCompleted;
    final effectivePosition = isScrubbing
        ? displayPosition
        : (controller.hasUnrenderedSeek
              ? (controller.pendingSeekTarget ?? controller.position)
              : controller.position);
    final iconSize = controller.isFullscreen
        ? _fullscreenIconSize
        : _inlineIconSize;
    final playBackgroundSize = iconSize + 10;
    final isLandscapeFullscreen =
        controller.isFullscreen &&
        MediaQuery.orientationOf(context) == Orientation.landscape;
    final insets = MediaQuery.viewPaddingOf(context);
    return AnimatedPositioned(
      duration: const Duration(milliseconds: 250),
      bottom: showControls ? 0 : -_toolbarHeight,
      left: 0,
      right: 0,
      child: IgnorePointer(
        ignoring: !showControls,
        child: ExcludeSemantics(
          excluding: !showControls,
          child: Container(
            height: _toolbarHeight,
            padding: isLandscapeFullscreen
                ? EdgeInsets.only(
                    left: insets.left + _landscapeEdgeInset,
                    right: insets.right + _landscapeEdgeInset,
                  )
                : const EdgeInsets.symmetric(horizontal: 4),
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.bottomCenter,
                end: Alignment.topCenter,
                colors: [Colors.black87, Colors.transparent],
              ),
            ),
            child: Row(
              children: [
                SizedBox.square(
                  dimension: kMinInteractiveDimension,
                  child: IconButton(
                    onPressed: canPause ? controller.pause : controller.play,
                    alignment: Alignment.center,
                    padding: EdgeInsets.zero,
                    iconSize: playBackgroundSize,
                    icon: SizedBox.square(
                      dimension: playBackgroundSize,
                      child: DecoratedBox(
                        decoration: const BoxDecoration(
                          color: Colors.black38,
                          shape: BoxShape.circle,
                        ),
                        child: Center(
                          child: Icon(
                            canPause ? Icons.pause : Icons.play_arrow,
                            size: iconSize,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                if (controller.isLive) ...[
                  const SizedBox(width: 4),
                  const _ModernLiveBadge(),
                  const Spacer(),
                ] else ...[
                  Expanded(
                    child: InteractivePlayerSeekBar(
                      position: effectivePosition,
                      duration: controller.duration,
                      buffered: controller.bufferedDuration,
                      onSeek: onSeek,
                      trackHeight: 3,
                      draggingTrackHeight: 5,
                      thumbRadius: 5,
                      draggingThumbRadius: 7,
                      trackColor: Colors.white30,
                      activeColor: Colors.white,
                      bufferedColor: Colors.white54,
                      thumbColor: Colors.white,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '${formatPlayerDuration(effectivePosition)} / ${formatPlayerDuration(controller.duration)}',
                    maxLines: 1,
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w500,
                      fontFeatures: [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
                IconButton(
                  onPressed: controller.toggleFullscreen,
                  iconSize: iconSize,
                  icon: Icon(
                    controller.isFullscreen
                        ? Icons.fullscreen_exit
                        : Icons.fullscreen,
                    color: Colors.white,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget buildLoading(BuildContext context) => const Center(
    child: SizedBox(
      width: 26,
      height: 26,
      child: CircularProgressIndicator(
        color: Color(0xFFFFFFFF),
        strokeWidth: 2.0,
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
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.error_outline, color: Colors.white60, size: 42),
          const SizedBox(height: 14),
          Text(
            errorTitle,
            style: const TextStyle(color: Colors.white, fontSize: 15),
          ),
          const SizedBox(height: 6),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 40),
            child: Text(
              errorMsg,
              style: const TextStyle(color: Colors.white54, fontSize: 12),
              textAlign: TextAlign.center,
              maxLines: 2,
            ),
          ),
          const SizedBox(height: 16),
          ElevatedButton(
            onPressed: onRetry,
            style: ElevatedButton.styleFrom(backgroundColor: Colors.white24),
            child: Text(
              retryLabel,
              style: const TextStyle(color: Colors.white),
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

typedef BrightonModernUiDelegate = ModernUIDelegate;

class _ModernLiveBadge extends StatelessWidget {
  const _ModernLiveBadge();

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
