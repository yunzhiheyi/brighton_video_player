import 'package:flutter/material.dart';
import 'package:audio_video_progress_bar/audio_video_progress_bar.dart';

import '../controller.dart';
import 'ui_delegate.dart';

typedef BrightonVideoErrorBuilder =
    Widget Function(BuildContext context, String message, VoidCallback retry);

/// Default player UI with host-provided localized error copy.
class ModernUIDelegate extends BrightonVideoUiDelegate {
  static const _inlineIconSize = 18.0;
  static const _fullscreenIconSize = 22.0;
  static const _toolbarHeight = 60.0;
  static const _landscapeEdgeInset = 2.0;

  ModernUIDelegate({
    this.errorTitle = '视频加载失败',
    this.retryLabel = '点击重试',
    this.errorBuilder,
  });
  final String errorTitle, retryLabel;
  final BrightonVideoErrorBuilder? errorBuilder;

  @override
  Widget buildBackground(BuildContext context, bool showControls) {
    return AnimatedOpacity(
      opacity: showControls ? 0.5 : 0.0,
      duration: const Duration(milliseconds: 300),
      child: Container(color: Colors.black45), // 显示时背景变暗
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

    // 优先级 4: 到这里说明是“暂停”且“没在拖动”且“没在缓冲”
    // 我们根据 showControls 来决定显隐动画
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
            }, // 既然到这里肯定是暂停态，直接点播放
            child: ClipOval(
              child: Material(
                color: Colors.black54,
                child: SizedBox.square(
                  dimension: controller.isFullscreen ? 56 : 48,
                  child: Icon(
                    Icons.play_arrow,
                    size: controller.isFullscreen ? 28 : 24,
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
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    final playLabel = zh ? '播放' : 'Play';
    final pauseLabel = zh ? '暂停' : 'Pause';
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
            // 底部半透明遮罩，让文字更清晰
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
                tooltip: canPause ? pauseLabel : playLabel,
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
            Expanded(
              child: ProgressBar(
                // 如果在拖动中，使用临时进度 pendingSeek，否则使用 controller 真实进度
                progress: isScrubbing ? displayPosition : controller.position,
                total: controller.duration,
                buffered: controller.bufferedDuration,
                onSeek: onSeek,
                // onDragStart: (ThumbDragDetails details){
                //   controller.pause();
                // },
                barHeight: 3,
                thumbRadius: 6,
                baseBarColor: Colors.white30,
                progressBarColor: Colors.white,
                bufferedBarColor: Colors.white54,
                thumbColor: Colors.white,
                timeLabelTextStyle: const TextStyle(color: Colors.white),
              ),
            ),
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
    );
  }

  @override
  Widget buildLoading(BuildContext context) => const Center(
    child: SizedBox(
      width: 30,
      height: 30,
      child: CircularProgressIndicator(
        color: Color(0xFFFFFFFF), // 进度条颜色
        strokeWidth: 2.0, // 线条宽度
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
          const Icon(Icons.error_outline, color: Colors.white60, size: 48),
          const SizedBox(height: 16),
          Text(
            errorTitle,
            style: const TextStyle(color: Colors.white, fontSize: 16),
          ),
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 40),
            child: Text(
              errorMsg,
              style: const TextStyle(color: Colors.white54, fontSize: 12),
              textAlign: TextAlign.center,
              maxLines: 2,
            ),
          ),
          const SizedBox(height: 20),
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
  Widget buildPoster(BuildContext context, String? posterUrl, BoxFit fit) {
    return SizedBox.expand(
      child: posterUrl == null || posterUrl.isEmpty
          ? const ColoredBox(color: Colors.black)
          : Image.network(
              posterUrl,
              fit: fit,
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

typedef BrightonModernUiDelegate = ModernUIDelegate;
