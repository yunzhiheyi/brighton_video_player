# brighton_video_player 中文说明

Brighton 是面向 Android 和 iOS 的 Flutter 视频播放器。可在应用页面嵌入单视频播放，也可接入上下滑动的竖屏短视频 Feed。

[API 方法与参数](#api-reference)

## 技术栈

| 模块 | 实现 |
| --- | --- |
| 界面与控制 | Flutter 和 Dart 提供播放器组件、播放控制器与 Feed 界面。 |
| 原生播放 | 使用 Flutter 的 `video_player`。Android 底层是 Media3 ExoPlayer，iOS 底层是 AVFoundation 的 AVPlayer。 |
| 默认网络缓存 | `flutter_video_caching` 提供本地 HTTP 代理、分片缓存和后台下载队列。 |
| 可选 MP4 缓存 | Brighton 的 Dart 引擎使用 HTTP Range 请求、本地回环代理和区间磁盘缓存，通过 `RangeVideoCacheAdapter` 接入。 |
| 可选原生 Feed 适配器 | 仓库内提供 Android Media3 和 iOS AVFoundation 适配器，最多保留当前视频和相邻视频的三个播放器。 |

## 功能清单

- **视频来源**包括可附带请求头的 HTTP(S) 视频、本地文件、`file:` URI、Flutter 内置素材及已获读取权限的 Android `content://` 地址。
- **播放控制**包括播放、暂停、进度跳转、循环播放及内嵌与全屏切换。横竖屏方向可由宿主配置。
- **播放器界面**提供内置控件和封面，可用 `BoxFit` 配置视频及封面的填充方式，也可通过 UI delegate 自定义控件与错误提示。
- **网络选路**支持自动、仅直连、代理优先三种策略，代理播放失败时可回退到源站。
- **缓存与离线播放**支持预缓存开头分片、后台下载、取消下载、查询和清理缓存。将视频标记为可离线播放前，可检查缓存是否完整。
- **竖屏短视频 Feed**支持整页上下滑动、Flutter 业务浮层、进度拖动、下拉刷新和游标分页。详见 [Flutter Feed 接入说明](docs/flutter-feed-integration.md)。

## 功能演示

pub.dev 包页面的演示为 iOS 模拟器实录，依次展示本地 MP4 播放、暂停、拖动进度和进入全屏。素材节选自 [Big Buck Bunny](https://peach.blender.org/about/)，© 2008 Blender Foundation / www.bigbuckbunny.org，采用 [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/) 授权。

## 1. 安装

主库要求 Flutter 3.44.0、Dart 3.12.0 或更高版本。当前移动端依赖要求 Android API 24、iOS 15 或更高版本。

在你的 Flutter 项目根目录执行：

```bash
flutter pub add brighton_video_player:^2.0.2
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
  默认直连。存在本地完整缓存提示时，优先使用本地代理。
- `BrightonPlaybackStrategy.directOnly`
  始终使用原始 URL 直连播放。
- `BrightonPlaybackStrategy.proxyPreferred`
  优先走本地代理，如果代理初始化失败则自动回退到原始地址。

大多数场景建议直接使用 `auto`。

## API Reference

以下列出单播放器、网络缓存和竖屏 Feed 的接入 API。构造方法使用命名参数。方法签名中放在 `{}` 里的参数为可选命名参数。

### BrightonVideoController 构造参数

| 参数 | 类型 | 默认值 | 用途 |
| --- | --- | --- | --- |
| `sourceUrl` | `String` | 必填 | 网络 URL、本地文件路径、`file:` URI、Flutter 素材，或已获得读取权限的 Android `content://` 地址。 |
| `autoPlay` | `bool` | `false` | 控制器就绪后自动请求播放。 |
| `loop` | `bool` | `false` | 播完后循环播放。 |
| `httpHeaders` | `Map<String, String>?` | `null` | 用于网络播放和缓存的请求头，例如 `Authorization`。 |
| `customCacheId` | `String?` | `null` | 自定义缓存标识，默认适配器读取 `CUSTOM-CACHE-ID` 请求头。 |
| `enableBackgroundCaching` | `bool` | `false` | 网络视频采用直连路由且初始化成功后，自动安排后台下载。 |
| `backgroundCacheDelay` | `Duration` | 2 秒 | 自动安排后台下载前的等待时间。 |
| `playbackStrategy` | `BrightonPlaybackStrategy` | `auto` | 控制网络视频选择源站或本地代理的策略。 |
| `cacheAdapter` | `VideoCacheAdapter?` | `FlutterVideoCacheAdapter()` | 自定义缓存和播放路由实现。 |
| `initializationTimeout` | `Duration` | 12 秒 | 直连或本地来源的播放器初始化时限。 |
| `proxyTimeout` | `Duration` | 3 秒 | 使用已解析的本地代理地址初始化播放器的时限。 |
| `viewType` | `VideoViewType?` | Texture 渲染 | 显式指定底层画面渲染方式。 |
| `playerFactory` | `BrightonPlayerFactory?` | `null` | 自定义播放器创建。接收 `(Uri uri, Map<String, String> headers, VideoViewType viewType)`，返回 `VideoPlayerController`。 |
| `frameBinding` | `BrightonFrameBinding?` | `null` | 绑定可选的原生帧诊断。 |

### 播放方法与状态

| 方法 | 返回值 | 参数与行为 |
| --- | --- | --- |
| `initialize()` | `Future<void>` | 初始化播放器，`BrightonVideoPlayer` 会自动调用。手动调用后可读取 `isInitialized` 和 `hasError` 确认结果。 |
| `play()` | `Future<void>` | 请求播放。视频播完后再调用会从头重播。 |
| `pause()` | `Future<void>` | 请求暂停，缓冲期间也可以调用。 |
| `seekTo(Duration target)` | `Future<void>` | 跳至从视频起点计算的位置。负数按零处理，超过已知总时长时跳至末尾。 |
| `enterFullscreen()`、`exitFullscreen()`、`toggleFullscreen()` | `void` | 更新全屏状态，由关联的 `BrightonVideoPlayer` 管理全屏页面。 |
| `recoverAfterResume()` | `Future<void>` | 应用回到前台时恢复代理播放，播放器组件会自动调用。 |
| `dispose()` | `void` | 销毁控制器并开始释放播放器资源，可在宿主的 `State.dispose()` 中调用。 |
| `close()` | `Future<void>` | 销毁控制器并等待资源释放。切换控制器前需要等待旧播放器释放时使用。 |

`position` 和 `duration` 都是 `Duration`。用 `isPlaying` 查看底层播放器状态，用 `isPlayRequested` 读取用户最近一次播放或暂停意图。控件还可以读取 `isBuffering`、`isCompleted` 和 `hasError`。发生错误时，通过 `errorType` 和 `errorMessage` 获取错误分类与友好文案。控制器会通知进度和状态变化，`presentation` 提供画面和控件相关变化，`events` 提供播放诊断事件。

### BrightonVideoPlayer 构造参数

| 参数 | 类型 | 默认值 | 用途 |
| --- | --- | --- | --- |
| `controller` | `BrightonVideoController` | 必填 | 由宿主创建和释放的控制器。 |
| `key` | `Key?` | `null` | Flutter 组件标识。 |
| `posterUrl` | `String?` | `null` | 封面图片地址，观察到播放进度推进前显示。 |
| `fit` | `BoxFit` | `BoxFit.contain` | 视频和封面的填充方式。 |
| `uiDelegate` | `BrightonVideoUiDelegate?` | 内置 UI | 自定义播放器控件和反馈界面。 |
| `showDebugInfo` | `bool` | `false` | 在播放器上显示路由、主机和缓存状态。 |
| `autoRotate` | `bool` | `false` | 设置 `restoreOrientations` 后，横向视频初始化完成时可自动横屏。 |
| `fullscreenOrientations` | `List<DeviceOrientation>` | `landscapeLeft` 和 `landscapeRight` | 播放器管理全屏方向时允许的方向。 |
| `restoreOrientations` | `List<DeviceOrientation>?` | `null` | 退出全屏后恢复的宿主方向。留空时沿用宿主方向策略。 |

### 缓存 API

这些方法作用于当前控制器的 `sourceUrl`。本地来源跳过网络缓存，`isCached()` 对本地来源返回 `false`。

| 方法 | 返回值 | 参数与行为 |
| --- | --- | --- |
| `preCache({bool downloadNow = true})` | `Future<void>` | 预缓存视频开头，默认适配器以头两段为目标。`true` 会立即请求下载，`false` 会把任务交给默认适配器排队。 |
| `downloadInBackground()` | `Future<void>` | 请求完整缓存，默认适配器会安排下载任务。显示「可离线播放」前应检查完整缓存状态。 |
| `isCached({bool checkFull = false})` | `Future<bool>` | 默认检查初始缓存分片。传 `true` 检查完整视频。控制器为每次检查设置 3 秒超时。 |
| `refreshCacheState()` | `Future<void>` | 更新 `cacheState` 与 `cacheStateError` 并通知监听器。 |
| `cancelBackgroundDownload()` | `Future<void>` | 在适配器支持取消时，撤销该 URL 的预备和下载任务。使用相同 URL 的其他播放器也可能受影响。 |
| `removeCache({bool singleFile = false})` | `Future<void>` | 取消下载并清理该 URL 的缓存。默认适配器的 `false` 清理分片目录，`true` 只删除以 URL 为键的单文件条目。MP4 分片缓存使用默认值。 |

需要鉴权的视频，在创建控制器时传入 `httpHeaders`，播放与缓存就会使用同一组请求头。

```dart
final cached = await _controller.isCached(checkFull: true);
if (!cached) {
  await _controller.preCache(downloadNow: true);
}
```

### 缓存初始化与配置

`BrightonVideoBootstrap.ensureInitialized({BrightonVideoCacheConfig config = const BrightonVideoCacheConfig()})` 和 `BrightonVideoBootstrap.restorePlaybackHints({BrightonVideoCacheConfig config = const BrightonVideoCacheConfig()})` 均返回 `Future<void>`。前者启动默认代理并读取缓存选路提示，后者只读取提示。请在默认适配器首次初始化前统一配置。

| `BrightonVideoCacheConfig` 参数 | 类型 | 默认值 | 用途 |
| --- | --- | --- | --- |
| `maxMemoryCacheSize` | `int` | 32 MB | 代理的内存缓存上限。 |
| `maxStorageCacheSize` | `int` | 512 MB | 代理的磁盘缓存上限。 |
| `maxConcurrentDownloads` | `int` | 2 | 代理的并行下载数上限。 |
| `segmentSize` | `int` | 2 MB | 默认代理的分片大小。 |
| `cacheDir` | `String` | `''` | 默认使用应用缓存目录，可传自定义路径。 |
| `logPrint` | `bool` | `false` | 是否输出默认代理日志。 |

这里的缓存容量按十进制 MB 计算。可选的 `RangeVideoCacheAdapter` 要求传入 `source: MediaSource`、`loader: Mp4RangeLoader` 和 `proxy: Mp4LoopbackProxy`。`preloadBytes: int?` 默认为 `loader.maxRangeBytes`，显式传入时也必须与它相等。`maxFullDownloadBytes: int` 默认为 512 MiB。使用这个适配器时，控制器与 `MediaSource` 的 URL 和请求头应一致。`preCache(downloadNow: false)` 会跳过预缓存，完整下载会等待所有区间覆盖完成。详见 [Range 适配器源码](lib/src/range_cache_adapter.dart)和[自定义缓存接口](lib/src/cache_adapter.dart)。

### 自定义控件与错误界面

`ModernUIDelegate` 接受 `errorTitle: String = '视频加载失败'`、`retryLabel: String = '点击重试'` 和 `errorBuilder: BrightonVideoErrorBuilder? = null`。错误构建器接收 `(BuildContext context, String message, VoidCallback retry)` 并返回 `Widget`。

`BrightonVideoUiDelegate` 的以下方法均返回 `Widget`。`context` 为 `BuildContext`，`controller` 为 `BrightonVideoController`，`showControls` 和 `isScrubbing` 为 `bool`。

| 方法 | 参数说明 |
| --- | --- |
| `buildBackground(context, showControls)` | Flutter 上下文和控件显示状态。 |
| `buildTopBar(context, controller, showControls)` | 上下文、当前控制器和控件显示状态。 |
| `buildCenterControl(context, controller, showControls, isScrubbing, restartControls)` | 上下文、控制器、显示状态、是否正在拖动进度条，以及为已显示的控件重置自动隐藏计时的 `VoidCallback`。 |
| `buildBottomBar(context, controller, showControls, isScrubbing, displayPosition, onSeek)` | 上下文、控制器、显示状态、拖动状态、拖动时的 `Duration` 位置，以及提交定位目标的 `ValueChanged<Duration>` 回调。未拖动时用 `controller.position`。 |
| `buildLoading(context)` | 构建加载反馈的上下文。 |
| `buildError(context, errorMsg, onRetry)` | 上下文、`String` 错误文案和 `VoidCallback` 重试回调。 |
| `buildPoster(context, posterUrl, fit)` | 上下文、`String?` 封面地址和 `BoxFit`。 |

### 竖屏 Feed

| `BrightonFeedController<T>` 参数 | 默认值 | 用途 |
| --- | --- | --- |
| `loadPage: BrightonFeedLoader<T>` | 必填 | 接收 `BrightonFeedRequest`，返回 `Future<BrightonFeedPage<T>>`。 |
| `itemId: String Function(T item)` | 必填 | 返回稳定的视频 ID，用于选中项和列表去重。 |
| `mediaBuilder: BrightonFeedMedia Function(T item)` | 必填 | 把业务数据转换为授权媒体来源与文件字节数。 |
| `playback: BrightonFeedPlayback` | 必填 | Feed 使用的播放适配器。 |
| `loadAhead: int` | `2` | 当前项之后剩余条数不超过该值时请求下一页。 |
| `initialIndex: int` | `0` | 首次加载选择的索引，从 0 开始。后续刷新选中第一条。 |
| `requestTimeout: Duration` | 15 秒 | 每次列表接口请求的超时。 |

分页回调可读取 `request.cursor`（`Object?`）、`request.isRefresh` 和 `request.isTailCheck`。HTTP 客户端支持取消时，可接入 `request.cancelled`（`Future<void>`）来停止过期请求。可用 `request.isCancelled` 查询是否已取消。回调返回 `BrightonFeedPage<T>(items: ..., hasMore: ..., nextCursor: ...)`，其中 `items`、`hasMore` 必填，`nextCursor` 默认 `null`。`BrightonFeedMedia` 要求传入 `source: MediaSource` 和 `contentLength: int`，长度以字节计。

| `BrightonFeedView<T>` 参数 | 默认值 | 用途 |
| --- | --- | --- |
| `controller: BrightonFeedController<T>` | 必填 | 此 Feed 视图使用的控制器。 |
| `key: Key?` | `null` | Flutter 组件标识。 |
| `overlayBuilder: BrightonFeedOverlayBuilder<T>` | 必填 | 接收 `(BuildContext context, T item, int index)` 并返回当前页的业务浮层。 |
| `posterBuilder: Widget Function(BuildContext context, T item)?` | `null` | 按条目构建封面。 |
| `strings: BrightonFeedStrings` | 内置中文文案 | 定制加载、空列表和错误提示等文字。 |
| `errorBuilder: BrightonFeedErrorBuilder?` | `null` | 接收 `(BuildContext context, BrightonFeedErrorKind kind, VoidCallback? retry)` 并返回错误界面。释放失败时 `retry` 为 `null`。 |

`BrightonFeedStrings` 的各字段默认采用中文文案。`empty`、`noMore`、`checkForMore` 用于列表状态，`checking`、`loadingNext`、`buffering`、`preparing` 用于加载反馈，`loadingLabel` 用于读屏提示，`releaseFailed`、`refreshFailed`、`playbackFailed`、`pageFailed` 用于错误提示。

| `BrightonFeedController<T>` 方法 | 返回值 | 参数与行为 |
| --- | --- | --- |
| `initialize()`、`refresh()` | `Future<void>` | 初次加载或从头刷新列表。Feed 视图会自动调用初始化。 |
| `loadMore({bool retry = false})` | `Future<void>` | 追加下一页。分页失败后传 `retry: true` 可重试。 |
| `checkTail()` | `Future<void>` | 在前台浏览到最后一条时主动检查新数据，已到末页也可以调用。 |
| `select(int index, {bool force = false})` | `Future<void>` | 选择从 0 开始的列表索引。需要重新选择当前项时传 `force: true`。 |
| `setPlaying(bool playing)` | `Future<void>` | `true` 请求播放，`false` 请求暂停。 |
| `seek(Duration target)` | `Future<bool>` | 定位当前视频。当前无法定位或定位失败时返回 `false`。 |
| `suspend()`、`foreground()` | `Future<void>` | 在页面或 Tab 隐藏、重新显示时调用。回到前台保持暂停。 |
| `close()`、`dispose()` | `Future<void>`、`void` | 打开另一个播放页面前可等待 `close()` 完成，在宿主的 `State.dispose()` 中调用 `dispose()` 销毁控制器和适配器。 |

列表状态可读取 `items`、`index`、`currentItem`、`hasMore` 及加载和错误字段。通过 `playback.progress` 监听 `BrightonFeedProgress`，获取当前项 ID、位置、时长、播放与缓冲状态及可选错误。完整分页和原生适配器示例见 [Flutter Feed 接入说明](docs/flutter-feed-integration.md)。

需要自行管理单个活动控制器时，可使用 `BrightonFeedSession(prefetch: ..., controllerFactory: ..., activationTimeout: ...)`。`prefetch` 传入 `FeedPrefetchCoordinator`，`controllerFactory` 接收 `MediaSource` 并返回 `BrightonVideoController`，`activationTimeout` 默认 15 秒，用于限制释放和初始化的等待时间。

| 方法 | 返回值 | 参数与行为 |
| --- | --- | --- |
| `activate(MediaSource source, {MediaSource? next})` | `BrightonFeedActivation` | 选中 `source`，可选传入下一条用于预取。等待 `activation.ready` 获取控制器。就绪前取消时返回 `null`，初始化失败时返回异步错误。 |
| `activation.cancel()`、`activation.cancelAndWait()` | `void`、`Future<void>` | 立即撤销本次选中。用 `cancelAndWait()` 等待播放器释放。 |
| `close()` | `Future<void>` | 关闭会话并等待进行中的选中任务和资源释放。 |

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
