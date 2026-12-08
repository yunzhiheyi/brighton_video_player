/// Bilingual localization (English default + Simplified Chinese) for the
/// Brighton Video Player example app.
enum DemoLanguage { en, zh }

class DemoL10n {
  const DemoL10n(this.language);

  static const DemoL10n en = DemoL10n(DemoLanguage.en);
  static const DemoL10n zh = DemoL10n(DemoLanguage.zh);

  final DemoLanguage language;

  bool get isZh => language == DemoLanguage.zh;

  String get appTitle => 'Brighton';
  String get languageToggleLabel => isZh ? 'EN' : '中文';
  String get subtitleTooltip => isZh ? '外挂字幕 (WebVTT)' : 'Subtitles (WebVTT)';
  String get diagnosticsTooltip => isZh ? '开发者诊断浮层' : 'Developer Diagnostics';
  String get toggleAspectTooltip => isZh ? '切换横竖屏预览' : 'Toggle 16:9 / 9:16';

  // Sections
  String get sectionMediaAndFeed => isZh ? '媒体源与信息流' : 'Media & Feed';
  String get sectionAppearanceAndRoute =>
      isZh ? '皮肤与播放路由' : 'Appearance & Route';
  String get sectionCacheAndTools =>
      isZh ? '缓存、续播与网络模拟' : 'Cache, Resume & Network';
  String get sectionTelemetry =>
      isZh ? '实时诊断与系统桥接' : 'Telemetry & System Bridge';

  // Source & Feed
  String get videoSampleLabel => isZh ? '选择示例视频' : 'Video Sample';
  String get shortVideoFeedTitle => isZh ? '抖音沉浸信息流' : 'Short-Video Feed';
  String get shortVideoFeedSubtitle =>
      isZh ? 'L2 三槽位预热 + L1 首段字节预载' : 'L2 3-slot prewarm + L1 byte prefetch';

  // Skin & Strategy
  String get skinLabel => isZh ? '播放器皮肤' : 'Player Skin';
  String get routeLabel => isZh ? '网络路由' : 'Playback Route';
  String get routeAuto => 'Auto';
  String get routeDirect => 'Direct';
  String get routeLegacyProxy => 'Proxy';
  String get routeRangeProxy => isZh ? 'Range 代理' : 'Range proxy';
  String get rangeProxyTitle => isZh ? 'MP4 Range 本地代理' : 'MP4 Range Proxy';
  String get rangeProxySubtitle => isZh
      ? '启用回环分片代理与 LRU 磁盘缓存（失败自动回源）'
      : 'Loopback range proxy with LRU disk cache & origin fallback';

  // Cache & Resume & Network
  String get reopenResume => isZh ? '重新打开（续播）' : 'Reopen (Resume)';
  String get clearResume => isZh ? '清除续播' : 'Clear resume';
  String get preCache => isZh ? '预缓存首段' : 'Pre-cache';
  String get fullDownload => isZh ? '整片下载' : 'Full download';
  String get removeCache => isZh ? '清理缓存' : 'Remove cache';
  String get networkSimulatorLabel => isZh ? '弱网/断网状态模拟' : 'Network Simulator';
  String get netNormal => isZh ? '正常' : 'Normal';
  String get netWeak => isZh ? '弱网' : 'Weak';
  String get netOffline => isZh ? '离线' : 'Offline';
  String get netCellular => isZh ? '流量' : 'Cellular';

  // Telemetry & Bridge
  String get metricTtff => 'TTFF';
  String get metricInit => isZh ? '初始化' : 'Init';
  String get metricRoute => isZh ? '路由 / 格式' : 'Route / Format';
  String get metricCache => isZh ? '缓存状态' : 'Cache State';
  String get metricStalls => isZh ? '卡顿次数' : 'Stalls';
  String get bridgeBrightness => isZh ? '亮度' : 'Bright';
  String get bridgeVolume => isZh ? '音量' : 'Vol';
  String get bridgeKeepAwake => isZh ? '常亮' : 'Awake';
  String get bridgeAudioFocus => isZh ? '音频焦点' : 'Audio';
  String get onLabel => 'ON';
  String get offLabel => 'OFF';
  String get eventsTitle => isZh ? '控制器事件时间线' : 'Controller Event Timeline';
  String get eventsEmpty => isZh ? '暂无事件记录' : 'No events recorded yet';

  // Toasts & Messages
  String get pipRequestedToast => isZh
      ? '已通过 BrightonSystemBridge 请求进入画中画'
      : 'Picture-in-Picture requested via BrightonSystemBridge';
  String qualitySwitchedToast(String label) =>
      isZh ? '清晰度已切换为 $label' : 'Quality switched to $label';
  String get singleSampleToast =>
      isZh ? '当前列表仅 1 个示例视频' : 'Only 1 sample in the current list';
  String get castTappedToast => isZh ? '点击了投屏按钮' : 'Cast button tapped';
  String get settingsTappedToast => isZh ? '点击了设置按钮' : 'Settings button tapped';
  String get resumeClearedToast =>
      isZh ? '已清除断点续播记录' : 'Playback resume history cleared';
  String get nativeDemoNeedsNetwork =>
      isZh ? '原生演示需要配置网络 MP4 素材。' : 'Native demos require network MP4 samples.';
  String get cacheActionFailed => isZh
      ? '缓存操作失败，请检查资源与网络连接。'
      : 'Cache action failed. Check the resource and network.';
  String get releaseFailedError =>
      'Player release failed. Restart the demo before opening another player.';
  String get releaseStoppedSnack =>
      'Playback stopped because release did not complete. Restart the demo.';

  // Demo Subtitles
  String get demoSubtitleVtt => isZh
      ? '''
WEBVTT

00:00.500 --> 00:04.500
Brighton Video Player · 支持 WebVTT / SRT 外挂字幕

00:05.000 --> 00:10.000
支持 MP4 / MOV / HLS 多格式识别与清晰度切换

00:10.500 --> 00:16.000
点击顶栏分析图标可查看 TTFF 与缓冲率诊断浮层
'''
      : '''
WEBVTT

00:00.500 --> 00:04.500
Brighton Video Player · Native WebVTT & SRT captions

00:05.000 --> 00:10.000
Auto-detects MP4, MOV, HLS & DASH with quality switching

00:10.500 --> 00:16.000
Tap the analytics icon above for live TTFF & cache telemetry
''';

  // Douyin Feed Page
  String get feedTabFollowing => isZh ? '关注' : 'Following';
  String get feedTabForYou => isZh ? '推荐' : 'For You';
  String feedCommentsHeader(int count, String title) =>
      isZh ? '$count 条评论 · $title' : '$count Comments · $title';
  String feedCopiedLink(String title) =>
      isZh ? '已复制视频链接：$title' : 'Copied link: $title';
  String get feedMockComment1 => isZh
      ? '三槽位预热池 + L1 字节预载下沉到 SDK 后，切换非常丝滑！'
      : 'L2 3-slot prewarm + L1 byte prefetch makes vertical swiping feel instant!';
  String get feedMockComment2 => isZh
      ? '长按 2 倍速和底部拖动进度条都很跟手，右上角还能看 TTFF。'
      : 'Long-press 2x boost, scrubbing, and the live TTFF HUD feel super crisp.';
  String get feedTime1 => isZh ? '2 分钟前' : '2m ago';
  String get feedTime2 => isZh ? '15 分钟前' : '15m ago';
}
