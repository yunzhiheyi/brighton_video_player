# brighton_video_player 中文说明

`brighton_video_player` 是一个基于 Flutter 的视频播放封装包，底层使用 `video_player` 和 `flutter_video_caching`，对外提供统一的控制器、缓存能力、默认播放器组件，以及可扩展的 UI delegate。

## 主要能力

- 统一的播放控制 API：播放、暂停、跳转、全屏
- 视频缓存能力：预缓存、后台完整下载、缓存检测、删除缓存
- 按策略选择直连/代理，代理失败时自动回源
- `poster` 和视频画面都支持 `BoxFit`
- 内置默认播放器 UI，也支持完全自定义皮肤

## 安装

在项目 `pubspec.yaml` 中加入：

```yaml
dependencies:
  brighton_video_player: ^1.0.2
```

然后执行：

```bash
flutter pub get
```

## 初始化

默认直连起播不需要等待代理初始化：

```dart
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MyApp());
}
```

旧缓存操作会按需初始化代理。如需配置或主动预热旧代理，可在首次缓存操作前调用 `BrightonVideoBootstrap.ensureInitialized()`。

## 快速开始

```dart
import 'package:flutter/material.dart';
import 'package:brighton_video_player/brighton_video_player.dart';

class VideoDemoPage extends StatefulWidget {
  const VideoDemoPage({super.key});

  @override
  State<VideoDemoPage> createState() => _VideoDemoPageState();
}

class _VideoDemoPageState extends State<VideoDemoPage> {
  late final BrightonVideoController _controller;

  @override
  void initState() {
    super.initState();
    _controller = BrightonVideoController(
      sourceUrl: 'https://commondatastorage.googleapis.com/gtv-videos-bucket/sample/BigBuckBunny.mp4',
      autoPlay: true,
      loop: true,
      playbackStrategy: BrightonPlaybackStrategy.auto,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: BrightonVideoPlayer(
          controller: _controller,
          posterUrl: 'https://commondatastorage.googleapis.com/gtv-videos-bucket/sample/images/BigBuckBunny.jpg',
          fit: BoxFit.cover,
          autoRotate: true,
        ),
      ),
    );
  }
}
```

## 播放策略

`BrightonVideoController` 支持 3 种播放路由策略：

- `BrightonPlaybackStrategy.auto`
  默认优先直连；如果资源已经完整缓存，则优先使用本地代理播放。
- `BrightonPlaybackStrategy.directOnly`
  始终使用原始 URL 直连播放。
- `BrightonPlaybackStrategy.proxyPreferred`
  优先走本地代理，如果代理初始化失败则自动回退到原始地址。

大多数场景建议直接使用 `auto`。

## 缓存 API

控制器提供以下缓存方法：

- `Future<void> preCache({bool downloadNow = true})`
- `Future<void> downloadInBackground()`
- `Future<bool> isCached({bool checkFull = false})`
- `Future<void> removeCache({bool singleFile = false})`
- `Future<void> refreshCacheState()`

示例：

```dart
final cached = await _controller.isCached(checkFull: true);
if (!cached) {
  await _controller.preCache(downloadNow: true);
}
```

如果视频请求依赖鉴权，请务必把相同的 `httpHeaders` 传给控制器。否则播放请求和缓存请求可能被识别成两份不同资源，导致缓存不命中。

## 自定义 UI

你可以通过 `uiDelegate` 自定义播放器外观：

```dart
class SimpleUiDelegate extends BrightonVideoUiDelegate {
  @override
  Widget buildBackground(BuildContext context, bool showControls) {
    return Container(color: showControls ? Colors.black38 : Colors.transparent);
  }

  @override
  Widget buildTopBar(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
  ) {
    return const SizedBox.shrink();
  }

  @override
  Widget buildCenterControl(
    BuildContext context,
    BrightonVideoController controller,
    bool showControls,
    bool isScrubbing,
    VoidCallback restartControls,
  ) {
    return const SizedBox.shrink();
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
    return const SizedBox.shrink();
  }

  @override
  Widget buildLoading(BuildContext context) {
    return const Center(child: CircularProgressIndicator());
  }

  @override
  Widget buildError(
    BuildContext context,
    String errorMsg,
    VoidCallback onRetry,
  ) {
    return Center(child: Text(errorMsg));
  }

  @override
  Widget buildPoster(BuildContext context, String? posterUrl, BoxFit fit) {
    return Container(color: Colors.black);
  }
}
```

## Example 工程

示例工程位于 `example/`，包含以下演示：

- 基础视频播放
- 全屏切换
- 缓存状态展示
- 预缓存、完整下载、删除缓存按钮
- 当前播放路由的调试信息展示

运行方式：

```bash
cd example
flutter pub get
flutter run
```

## 兼容别名

为了兼容旧代码，当前仍保留以下别名：

- `CachedVideoPlayer` -> `BrightonVideoPlayer`
- `JVideoController` -> `BrightonVideoController`
- `BrightonVideoUiDelegate` -> `JVideoUIDelegate`

新项目建议统一使用 `Brighton*` 命名。


## 当前开发版：MP4 与 Feed 增量实现

最低环境提升为 Flutter 3.44.0 / Dart 3.12.0；原有旧 SDK 项目需要先升级工具链。正式发布依赖已在 Flutter 3.47.5 / Dart 3.13.4 下通过 161 项标准 Flutter 测试和 15 项真实 HTTP 检查，真机播放仍待验收。本轮解析到的原生后端要求 Android API 24+、iOS 15+；Demo 已同步为 iOS 15。需要支持较低系统的业务工程，应先验证兼容依赖组合，再迁移。Android Gradle 8.14.4 使用 JDK 17 构建。

- `auto` 只根据内存中的完整缓存提示选择代理；未知时直接起播，缓存检查移到初始化之后。提示是可过期的性能建议，不是权限或媒体版本证明。
- 不默认完整下载。需要时显式调用 `downloadInBackground()`：旧适配器返回表示任务已提交；新 Range 适配器会等待并校验完整覆盖，不能将两者的完成语义混用。
- 连续 Seek 合并为最新排队目标；恢复期间可记录新进度、播放或暂停意图；原生调用完成后以最新意图为准。
- `controller.events` 提供单调时间的初始化、路由、回退、Seek 和进度事件，不含 URL、令牌或请求头。初始化和进度不是画面已显示的首帧证明。
- 直连不需要在 `runApp` 前等待代理初始化；显式调用缓存功能或选择代理时会按需初始化。
- 自定义适配器可选实现 `VideoCachePlaybackHint`，其方法必须立即返回内存提示，不执行网络或磁盘扫描。原来的 `VideoCacheAdapter` 方法保持兼容。

完整任务与真实验证边界见 [实施任务清单](docs/playback-engine-tasks.md) 和 [最新验证记录](docs/playback-engine-batch6-validation.md)。

新 MP4 通道使用显式 `RangeVideoCacheAdapter`，不默认替换旧路线；支持按窗口供数、控制器退出撤销路由与强版本缓存。Feed 提供可取消激活、等待旧播放器释放、下一条单窗口 L2 预取。`controller.close()` 可等待释放；`controller.presentation` 将界面状态与周期进度分开。接入与真实验收限制见 [第三轮说明](docs/playback-engine-batch3-validation.md)。

在正常开发环境执行 `./tool/check.sh`，可运行格式、分析、包测试、真实 HTTP 检查与示例测试。示例支持 `--dart-define=VIDEO_URL=...` 和 `--dart-define=PLAYBACK_STRATEGY=direct`（或 `proxy` / `auto` / `range`）。
