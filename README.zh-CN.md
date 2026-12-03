# brighton_video_player 中文说明

`brighton_video_player` 是一个基于 Flutter 的视频播放封装包，底层使用 `video_player` 和 `flutter_video_caching`，对外提供统一的控制器、缓存能力、默认播放器组件，以及可扩展的 UI delegate。

## 功能演示

pub.dev 包页面的演示为 iOS 模拟器实录，依次展示本地 MP4 播放、暂停、拖动进度和进入全屏。素材节选自 [Big Buck Bunny](https://peach.blender.org/about/)，© 2008 Blender Foundation / www.bigbuckbunny.org，采用 [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/) 授权。

## Flutter 竖屏短视频 Feed

已提供统一的 `BrightonFeedView<T>` / `BrightonFeedController<T>`：整页上下滑动、Flutter 信息层、横向进度拖动、顶部刷新和接口分页，两端可选原生适配器默认三槽。接入与请求取消、页面释放约定见 [Flutter Feed 接入说明](docs/flutter-feed-integration.md)。

## 主要能力

- 统一的播放控制 API：播放、暂停、跳转、全屏
- 视频缓存能力：预缓存、后台完整下载、缓存检测、删除缓存
- 按策略选择直连/代理，代理失败时自动回源
- `poster` 和视频画面都支持 `BoxFit`
- 内置默认播放器 UI，也支持完全自定义皮肤

## 1. 安装

主库要求 Flutter 3.44.0、Dart 3.12.0 或更高版本。当前移动端依赖要求 Android API 24、iOS 15 或更高版本。

在你的 Flutter 项目根目录执行：

```bash
flutter pub add brighton_video_player:^2.0.0
```

Android 应用如需播放网络视频，请在 `android/app/src/main/AndroidManifest.xml` 的 `<manifest>` 下加入联网权限，确保 Release 包也可访问网络：

```xml
<uses-permission android:name="android.permission.INTERNET" />
```

iOS 网络视频请使用 HTTPS 地址。

## 2. 跑通第一个网络视频

把下面完整代码保存为 `lib/main.dart`，然后执行 `flutter run`。播放器组件会初始化控制器并显示内置控件，离开页面时由页面释放控制器。

```dart
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:flutter/material.dart';

void main() => runApp(const MaterialApp(home: VideoPage()));

class VideoPage extends StatefulWidget {
  const VideoPage({super.key});

  @override
  State<VideoPage> createState() => _VideoPageState();
}

class _VideoPageState extends State<VideoPage> {
  late final BrightonVideoController _controller = BrightonVideoController(
    sourceUrl: 'https://flutter.github.io/assets-for-api-docs/assets/videos/bee.mp4',
    autoPlay: true,
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: AspectRatio(
            aspectRatio: 16 / 9,
            child: BrightonVideoPlayer(
              controller: _controller,
              fit: BoxFit.contain,
            ),
          ),
        ),
      ),
    );
  }
}
```

切换视频时，用新地址创建控制器并释放旧控制器。若新播放器需要等旧的原生资源释放完，可调用 `await oldController.close()`。

## 3. 播放本地文件或内置素材

继续向 `sourceUrl` 传值，根据视频来源选择：

| 来源 | 传入值 |
| --- | --- |
| 文件选择器或应用录像 | 应用可读取的文件路径，例如 `pickedFile.path` |
| 本地文件 URI | `file:///...`，可用 `File(path).uri.toString()` 生成 |
| Flutter 内置素材 | `assets/videos/intro.mp4` 或 `asset:///assets/videos/intro.mp4` |
| Android 系统文件选择器 | 已授权应用读取的 `content://...` 地址 |

播放内置素材时，先把视频放到项目目录，再在应用的 `pubspec.yaml` 注册，执行 `flutter pub get` 并重新运行应用。

```yaml
flutter:
  assets:
    - assets/videos/intro.mp4
```

然后把第 2 步的 `sourceUrl` 换成 `'assets/videos/intro.mp4'` 或文件选择器返回的路径。本地播放会直接读取原文件并跳过网络缓存，`isCached()` 返回 `false`，`removeCache()` 会保留原文件。

## 4. 配置全屏与横屏

点击内置全屏按钮会打开全屏页面。默认沿用宿主方向锁。宿主平时锁定竖屏、全屏时需要横屏的应用，可以先导入 `package:flutter/services.dart`，再像下面这样传入退出全屏后应该恢复的方向：

```dart
BrightonVideoPlayer(
  controller: _controller,
  restoreOrientations: const [DeviceOrientation.portraitUp],
)
```

启用播放器方向管理后，全屏默认允许两个横屏方向。可用 `fullscreenOrientations` 自定义全屏可用方向。

## 播放策略

`BrightonVideoController` 对网络视频支持 3 种播放路由策略：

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
- `Future<void> cancelBackgroundDownload()`
- `Future<void> removeCache({bool singleFile = false})`
- `Future<void> refreshCacheState()`

普通直连播放可直接启动。网络缓存操作会按需初始化代理，也可以在第一次调用缓存前执行 `BrightonVideoBootstrap.ensureInitialized()` 来配置或预热代理。

```dart
final cached = await _controller.isCached(checkFull: true);
if (!cached) {
  await _controller.preCache(downloadNow: true);
}
```

完整下载使用 `downloadInBackground()`。默认缓存适配器会将任务加入队列。界面提示「可离线播放」前，用 `isCached(checkFull: true)` 确认文件完整。只清理当前视频的缓存时，调用 `await _controller.removeCache(singleFile: true)`。

需要鉴权的视频，请在创建控制器时传入 `httpHeaders`，播放和查缓存都会使用这组请求头。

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

完整示例位于 GitHub 仓库的 `example/`，使用仓库内的可选原生适配器，包含：

- 基础视频播放
- 全屏切换
- 缓存状态展示
- 预缓存、完整下载、删除缓存按钮
- 当前播放路由的调试信息展示

运行方式：

```bash
git clone https://github.com/yunzhiheyi/brighton_video_player.git
cd brighton_video_player/example
flutter pub get
flutter run
```

## 兼容别名

为了兼容旧代码，当前仍保留以下别名：

- `CachedVideoPlayer` -> `BrightonVideoPlayer`
- `JVideoController` -> `BrightonVideoController`
- `BrightonVideoUiDelegate` -> `JVideoUIDelegate`

新项目建议统一使用 `Brighton*` 命名。


## 可选 MP4 与 Feed 引擎

仓库的完整示例和可选原生适配器要求 Flutter 3.47.0、Dart 3.13.0 或更高版本。

- `auto` 只根据内存中的完整缓存提示选择代理；未知时直接起播，缓存检查移到初始化之后。提示是可过期的性能建议，不是权限或媒体版本证明。
- 不默认完整下载。需要时显式调用 `downloadInBackground()`：旧适配器返回表示任务已提交；新 Range 适配器会等待并校验完整覆盖，不能将两者的完成语义混用。
- 连续 Seek 合并为最新排队目标；恢复期间可记录新进度、播放或暂停意图；原生调用完成后以最新意图为准。
- `controller.events` 提供单调时间的初始化、路由、回退、Seek 和进度事件，不含 URL、令牌或请求头。初始化和进度不是画面已显示的首帧证明。
- 直连不需要在 `runApp` 前等待代理初始化；显式调用缓存功能或选择代理时会按需初始化。
- 自定义适配器可选实现 `VideoCachePlaybackHint`，其方法必须立即返回内存提示，不执行网络或磁盘扫描。原来的 `VideoCacheAdapter` 方法保持兼容。

使用 `RangeVideoCacheAdapter` 可启用 MP4 区间缓存，支持按窗口供数、控制器退出撤销路由与强版本缓存。Feed 提供可取消激活、等待旧播放器释放和下一条单窗口 L2 预取。`controller.close()` 可等待释放。`controller.presentation` 将界面状态与周期进度分开。

运行示例时，可通过 `--dart-define` 传入 `VIDEO_URL` 和 `PLAYBACK_STRATEGY`（`direct`、`proxy`、`auto` 或 `range`）。以下参数可开启可选后端或诊断功能。

| 参数 | 示例功能 |
| --- | --- |
| `NATIVE_FRAME_EVIDENCE=true` | iOS 和 Android 原生帧诊断 |
| `NATIVE_SHARED_CACHE=true` | Android 原生 MP4 共享缓存 |
| `IOS_RANGE_PREROLL=true` | iOS MP4 区间加载与预准备 |
| `IOS_NATIVE_FEED=true` | iOS 原生竖屏 Feed |
| `ANDROID_NATIVE_FEED=true` | Android 原生竖屏 Feed |

## 启动时恢复缓存选路提示

默认适配器可将已验证过的完整缓存提示保存为最多 128 个 SHA-256 键，不保存原 URL 或请求头。在应用启动阶段调用：

```dart
WidgetsFlutterBinding.ensureInitialized();
await BrightonVideoBootstrap.restorePlaybackHints();
```

这只读取小型提示文件，不开启代理或扫描视频分片。已有 `BrightonVideoBootstrap.ensureInitialized()` 的应用会同时恢复提示。随后 `auto` 选路可同步利用这些提示；未在启动阶段调用的应用仍保留原来的直接起播路径。提示不代替真实缓存校验：分片被系统清理时，播放仍按既有策略请求或回退到源站，状态查询会清除失效提示。缓存配置应在应用中统一设置一次。

`MediaSource(allowInsecureHeaders: false, ...)` 可选择拒绝“HTTP 明文 URL + 宿主请求头”；默认值保留旧接入兼容性。这项策略针对 `MediaSource` 输入，不作用于独立的默认 SDK 字符串 URL 接口。

内部采集工具开启 `--verify` 时，现在必须显式指定每一个允许访问及跳转到的媒体主机：

```sh
python3 tool/collect_housebell_samples.py --html saved-page.html --verify \
  --allow-media-host your-media-cdn.example --count 15 --minimum 12
```

允许列表按主机名精确匹配，不能仅把任意跳转域名都加入列表。未指定或样本不足时，工具保留原有已验证样本文件。

## 近期接口与行为变更补充

- **屏幕方向锁默认不接管**：`BrightonVideoPlayer.restoreOrientations` 默认值现为 `null`。若宿主需要播放器在 `autoRotate: true` 或全屏退出后恢复指定方向，请显式传入允许的 `restoreOrientations` 列表。
- **Feed 本地化、错误扩展与画面适配**：`BrightonFeedView` 新增 `strings`（`BrightonFeedStrings`）、`errorBuilder` 与画面 `fit`（通过 `BrightonIOSFeedPlayback(fit: ...)` / `BrightonAndroidFeedPlayback(fit: ...)` 配置）；`ModernUIDelegate` 新增 `errorTitle`、`retryLabel`、`errorBuilder`。详见 [Flutter Feed 接入说明](docs/flutter-feed-integration.md)。
- **首条进入前预热与原生缓存容量配置**：进入 Feed 前可调用 `BrightonIOSRangeCache().prewarm(...)` 或 `BrightonAndroidSharedCache().prewarm(...)` 预取首条视频数据头；在首次缓存读写前可调用 `BrightonIOSRangeCache().configure(maxStorageBytes: ...)`（默认 256 MiB）或 `BrightonAndroidSharedCache().configure(maxStorageBytes: ...)`（默认 128 MiB）调整磁盘上限。
