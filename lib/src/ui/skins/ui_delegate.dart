import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../../controller.dart';

/// [BrightonVideoUiDelegate] 是播放器皮肤代理抽象类。
/// 新增皮肤只需继承此类并组合 `ui/atoms/` 下的复用组件，无需修改播放内核。
abstract class BrightonVideoUiDelegate {
  /// Whether the delegate has locked screen gestures (such as swipe-to-seek,
  /// brightness/volume gestures, long-press speed boost, and double-tap).
  bool get isControlsLocked => false;

  /// Optional reactive lock state so the player presentation layer can update
  /// gesture arbitration immediately when the lock state changes.
  ValueListenable<bool>? get controlsLockedListenable => null;

  /// 构建背景遮罩
  Widget buildBackground(BuildContext context, bool showControls);

  /// 构建顶部工具栏
  Widget buildTopBar(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
  );

  /// 构建中间区域
  Widget buildCenterControl(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
    bool isScrubbing,
    VoidCallback restartControls,
  );

  /// 构建底部工具栏
  Widget buildBottomBar(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
    bool isScrubbing,
    Duration displayPosition,
    ValueChanged<Duration> onSeek,
  );

  /// 构建视频初始化前的加载状态
  Widget buildLoading(BuildContext context);

  /// 构建视频加载或播放出错时的 UI
  Widget buildError(
    BuildContext context,
    String errorMsg,
    VoidCallback onRetry,
  );

  /// 构建视频封面图
  Widget buildPoster(BuildContext context, String? posterUrl, BoxFit fit);
}

typedef JVideoUIDelegate = BrightonVideoUiDelegate;
