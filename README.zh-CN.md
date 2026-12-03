# brighton_video_player 中文说明

`brighton_video_player` 是一个基于 Flutter 的视频播放封装包，底层使用 `video_player` 和 `flutter_video_caching`，对外提供统一的控制器、缓存能力、默认播放器组件，以及可扩展的 UI delegate。

当前目录结构、三槽 Feed 技术架构、平台要求和最新测试结论见 [插件结构、技术架构与测试报告（2026-12-01）](docs/plugin-architecture-and-test-report-2026-12-01.md)。报告汇总截至第 43 批的验证数据，并列出尚未完成的验收项。

后续实测见 [第 44 批：官方直连对照与起播字节审计](docs/playback-engine-batch44-direct-startup-validation.md)：公网 60 次与本地 20 次对照、五条素材前缀解码验证，以及竖屏快滑/到底返回回归。本批保留现有播放器策略。

[第 45 批：紧邻条优先取数实验](docs/playback-engine-batch45-neighbour-data-validation.md)完成两组 ABBA；候选未取得稳定收益并在补充场景退化，已恢复原 2–4 数据窗口，普通演示保持构建 2024。

[第 46 批：插件示例接入与模拟器验收](docs/playback-engine-batch46-example-host-validation.md)补齐外部数据加载入口和路由可见性接入，两端模拟器验证快滑、刷新分页、Flutter 信息层和退出释放；普通演示升级为 2025，核心播放策略保持冻结。真实业务接口与真机验收仍待完成。

[第 47 批：长时快滑与弱网恢复](docs/playback-engine-batch47-soak-validation.md)完成 iOS 同字节本地链路和 Android 公网各五分钟循环、双端五项弱网及退出检查。iOS 公网主轮仍有一次 HTTP 无响应导致停靠失败，原记录保留，核心策略继续冻结；没有将本地通过当作公网问题已解决。

[第 48 批：独立单播放器验证](docs/playback-engine-batch48-single-player-validation.md)按要求停止滑动测试，检查五条素材完整播放、定位、竖屏全屏、弱网重试和释放。修复全屏返回后的帧观测持有问题；iOS 两路径五条均通过，Android 原生公网首轮两条失败和默认 PlatformView 黑屏继续保留。单播放器普通演示单独构建为 2026。

[第 49 批：Android 默认黑屏修复](docs/playback-engine-batch49-single-surface-fix.md)在官方裸 PlatformView 同样复现黑屏后，恢复控制器默认 Texture 输出，保留显式 viewType。五条公网素材的官方与原生缓存默认路径各 5/5 完整流程通过；上游 PlatformView 本身和历史公网停滞并未因此关闭，继续不测滑动组件。

[第 50 批：单播放器弱网暂停与恢复](docs/playback-engine-batch50-single-intent-recovery.md)复现并修复缓冲时漏发原生暂停、来数后自行续播的问题，同时修正默认界面的双击判断。新增 `isPlayRequested` 供 Flutter 控件读取用户意图，`isPlaying` 仍表示实际播放；两端 API/手势暂停恢复共 8/8 通过，保留历史公网停滞记录，未调缓存或水位参数。

[第 51 批：MP4 缓存状态与尾片命中](docs/playback-engine-batch51-mp4-cache-status.md)将默认缓存状态改为本地检查，避免慢 HEAD 触发 CACHE_ERROR，并对齐新预缓存尾片范围。双端源站离线时整文件校验、实际缓存播放、后段定位与重播通过；第三方 SDK 源码、并发和播放水位不变。

[第 52 批：MP4 准备取消](docs/playback-engine-batch52-cache-cancellation.md)修复等待 HEAD 时取消后仍新增下载任务的问题，取消后允许显式重新发起同一视频。保留已发 HEAD 的网络边界，核心播放策略继续冻结；旧 SDK 无 Range 请求和历史公网停滞仍分别保留。

[第 53 批：缓存下载连接取消](docs/playback-engine-batch53-active-download-cancel.md)在双端复现队列清空后分片 GET 仍等待响应头的问题，显式取消已有请求令牌，使取消和删除缓存及时关闭这些连接。没有改变播放与调度策略，正常控制器入口未复现的迟到入队方向继续不扩改。

[第 54 批：取消后的下载队列恢复](docs/playback-engine-batch54-cache-queue-recovery.md)修复取消或删除当前下载后，已提交的其他视频仍等待的问题。只在释放下载名额时唤醒原 SDK 调度器；不存在或尚未开始的目标不触发唤醒，核心播放策略继续冻结。

[第 55 批：取消后的缓存状态隔离](docs/playback-engine-batch55-cache-state-isolation.md)修复新查询复用旧查询及旧自动后台错误覆盖新状态的问题。71 项单元检查通过，双端十二轮立即重下的文件校验一致；iOS 离线 EOF 重播的主回归保留失败，修复前版本也同点失败，补充诊断通过未视作该问题已关闭。

## Flutter 竖屏短视频 Feed

已提供统一的 `BrightonFeedView<T>` / `BrightonFeedController<T>`：整页上下滑动、Flutter 信息层、横向进度拖动、顶部刷新和接口分页，两端可选原生适配器默认三槽。接入与请求取消、页面释放约定见 [Flutter Feed 接入说明](docs/flutter-feed-integration.md)。 验证与演示包见 [本批交付](docs/playback-engine-batch15-flutter-feed-validation.md)。

本轮沿既有优化方向补充了后台缓存索引扫描、Android 可配磁盘预算与连续预取、双端 Feed `BoxFit` 适配，以及宿主方向锁保护。配置方式和仍未完成的事项见 [优化跟进](docs/optimization-followup-2026-12-02.md)。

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

## 播放本地视频

直接把本地文件路径传给原来的 `sourceUrl` 即可。例如，文件选择器返回的 `pickedFile.path`：

```dart
final controller = BrightonVideoController(
  sourceUrl: pickedFile.path,
  autoPlay: true,
);
```

也支持 `file:///...`、Android 文件选择器返回的可读 `content://` 地址，以及在宿主 `pubspec.yaml` 中注册的素材，例如 `assets/videos/intro.mp4` 或 `asset:///assets/videos/intro.mp4`。

本地来源直接交给原生播放器，不经过网络代理。网络缓存方法对本地来源不操作，`isCached()` 返回 `false`，`removeCache()` 不会删除原文件。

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

最低环境提升为 Flutter 3.44.0 / Dart 3.12.0；原有旧 SDK 项目需要先升级工具链。当前验证组合（包括 Demo 可选本地帧扩展）已在 Flutter 3.47.5 / Dart 3.13.4 下通过 188 项标准 Flutter 测试和 15 项真实 HTTP 检查，真机播放仍待验收。本轮解析到的原生后端要求 Android API 24+、iOS 15+；Demo 已同步为 iOS 15。需要支持较低系统的业务工程，应先验证兼容依赖组合，再迁移。Android Gradle 8.14.4 使用 JDK 17 构建。

- `auto` 只根据内存中的完整缓存提示选择代理；未知时直接起播，缓存检查移到初始化之后。提示是可过期的性能建议，不是权限或媒体版本证明。
- 不默认完整下载。需要时显式调用 `downloadInBackground()`：旧适配器返回表示任务已提交；新 Range 适配器会等待并校验完整覆盖，不能将两者的完成语义混用。
- 连续 Seek 合并为最新排队目标；恢复期间可记录新进度、播放或暂停意图；原生调用完成后以最新意图为准。
- `controller.events` 提供单调时间的初始化、路由、回退、Seek 和进度事件，不含 URL、令牌或请求头。初始化和进度不是画面已显示的首帧证明。
- 直连不需要在 `runApp` 前等待代理初始化；显式调用缓存功能或选择代理时会按需初始化。
- 自定义适配器可选实现 `VideoCachePlaybackHint`，其方法必须立即返回内存提示，不执行网络或磁盘扫描。原来的 `VideoCacheAdapter` 方法保持兼容。

完整任务与真实验证边界见 [实施任务清单](docs/playback-engine-tasks.md) 和 [最新验证记录](docs/playback-engine-batch6-validation.md)。

新 MP4 通道使用显式 `RangeVideoCacheAdapter`，不默认替换旧路线；支持按窗口供数、控制器退出撤销路由与强版本缓存。Feed 提供可取消激活、等待旧播放器释放、下一条单窗口 L2 预取。`controller.close()` 可等待释放；`controller.presentation` 将界面状态与周期进度分开。接入与真实验收限制见 [第三轮说明](docs/playback-engine-batch3-validation.md)。

在正常开发环境执行 `./tool/check.sh`，可运行格式、分析、包测试、真实 HTTP 检查与示例测试。示例支持 `--dart-define=VIDEO_URL=...` 和 `--dart-define=PLAYBACK_STRATEGY=direct`（或 `proxy` / `auto` / `range`）。

可选 iOS Texture 帧证据与竖屏演示见 [第九轮原生验证](docs/playback-engine-batch9-native-validation.md)。默认官方后端不变；本地扩展与 Demo 需要 Flutter >=3.47 / Dart >=3.13，尚不替代真机或可见首帧验收。

Android 可选 Media3 帧回调、三路线模拟器验证与剩余边界见 [第九轮 Android 原生验证](docs/playback-engine-batch9-android-validation.md)。渲染前 PTS 与无 PTS 首帧回调分开报告，默认后端和竖屏演示保持不变。

Android 原生 MP4 预取与播放的共享缓存已作为独立实验接入，见 [第九轮原生缓存验证](docs/playback-engine-batch9-native-cache-validation.md)。Demo 使用 `NATIVE_SHARED_CACHE=true` 开启独立入口；默认路线不变，演示继续保持竖屏。

iOS MP4 区间增量供数、共享内存缓存与可取消 preroll 已通过独立实验接入。使用 `IOS_RANGE_PREROLL=true`，见 [iOS 区间与准备验证](docs/playback-engine-batch9-ios-range-preroll-validation.md)。演示保持竖屏，准备结果不升级为画面显示证据。

原生 Feed 本轮接入：iOS 待机 player/item/纹理复用、原生代次/声音租约、未消费输出回滚及数据预载降级，演示使用 `IOS_NATIVE_FEED=true` 并保持竖屏。详见 [第十轮验证与限制](docs/playback-engine-batch10-ios-native-feed-validation.md)；T23 双端真机与可见画面总验收尚未完成。

Android 原生 Feed 子批次已接入同一 ExoPlayer/Surface 预载接管、原生音频焦点/控制版本、回滚和数据预载降级；演示使用 `ANDROID_NATIVE_FEED=true`，继续保持竖屏。见 [Android Feed 验证与限制](docs/playback-engine-batch10-android-native-feed-validation.md)，双端真机/可见画面/硬件音频与性能门禁尚未完成。

第十一轮已接入 15 条 Housebell 原始视频，原生页面整页随手势上下滑动并循环播放；Android Profile 播放及后续目标新帧 15/15 通过。后续 iOS 批次已修复冷启动供数和旋转素材，模拟器整页滑动、持续播放及后续目标帧同样 15/15，通过 11 次 L3 复用；真机和发布性能仍待验收。详见 [Android 记录](docs/playback-engine-batch11-housebell-swipe-validation.md) 与 [iOS 后续验证](docs/playback-engine-batch12-ios-cold-start-validation.md)。

快滑第一批增加两端旧初始化/准备/预取取消、最新选择合并和控制命令优先，继续保持双槽及竖屏上下滑动。可控抢占结果与真实素材公网失败分别记录，见 [快滑验证](docs/playback-engine-batch13-fast-swipe-validation.md)。

三槽批次已加入协商三会话池、前后项独立准备、有限供数续读与选中项恢复，并保留完整缓存片段。Housebell 保持竖屏上下滑动，冷素材等待及真机门槛继续记录，见 [三槽与恢复验证](docs/playback-engine-batch14-three-slot-recovery-validation.md)。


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

剩余优化的保留、撤回及未解决事项见 [收尾评估](docs/optimization-completion-2026-12-02.md)。
