import 'package:flutter/material.dart';

import '../controller.dart';

/// [BrightonVideoUiDelegate] 是 UI 的代理抽象类。
/// 如果你想更换一套皮肤（比如从 YouTube 风格换成 TikTok 风格），
/// 只需要继承此类并实现以下方法，而不需要修改播放器的逻辑核心。
abstract class BrightonVideoUiDelegate {
  /// 构建背景遮罩（例如：当控制条显示时，视频变暗的半透明层）
  /// [showControls] 当前控制条是否处于显示状态
  Widget buildBackground(BuildContext context, bool showControls);

  /// 构建顶部工具栏（例如：返回按钮、标题、更多选项）
  Widget buildTopBar(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
  );

  /// 构建中间区域（例如：加载中的转圈圈、暂停时的大播放按钮）
  Widget buildCenterControl(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
    bool isScrubbing,
    VoidCallback restartControls,
  );

  /// 构建底部工具栏（例如：进度条、当前时间/总时长、全屏切换按钮）
  /// [isScrubbing] 用户是否正在拖动进度条
  /// [pendingSeek] 拖动中的即时位置（用于解决画面跟手问题，防止进度条跳动）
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

  /// 当视频加载或播放出错时显示的 UI
  /// [errorMsg] 错误详细信息
  /// [onRetry] 用户点击“重试”时的回调
  Widget buildError(
    BuildContext context,
    String errorMsg,
    VoidCallback onRetry,
  );

  /// 构建视频封面图
  /// [posterUrl] 封面的图片地址
  /// [fit] 图片填充模式
  Widget buildPoster(BuildContext context, String? posterUrl, BoxFit fit);
}

typedef JVideoUIDelegate = BrightonVideoUiDelegate;
