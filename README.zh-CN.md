# brighton_video_player 中文说明

`brighton_video_player` 是一个基于 Flutter 的视频播放封装包，底层使用 `video_player` 和 `flutter_video_caching`，对外提供统一的控制器、缓存能力、默认播放器组件，以及可扩展的 UI delegate。

## 主要能力

- 统一的播放控制 API：播放、暂停、跳转、全屏
- 视频缓存能力：预缓存、后台完整下载、缓存检测、删除缓存
- 本地代理优先播放，并在失败时自动回源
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

如果你需要启用本地代理缓存能力，建议在 `runApp` 之前完成初始化：

```dart
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await BrightonVideoBootstrap.ensureInitialized();
  runApp(const MyApp());
}
```

如果不初始化，普通直连播放通常仍可工作，但本地代理和缓存相关能力不一定能在首次播放前就绪。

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
