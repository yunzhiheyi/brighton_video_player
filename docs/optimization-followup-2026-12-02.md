# 2026-12-02 优化跟进

按用户提供的 Google 模型报告及当前源码继续优化。本轮没有运行对抗性检查，也没有改写此前批次的验收结果。

## 本轮改动

1. **Dart 缓存冷启动扫描移出 UI isolate**：`FileSpanCache` 在独立 isolate 中遍历目录、解析元数据、检查磁盘分片并清理遗留临时文件。初始化结果回传后，继续使用现有容量淘汰和读时 SHA-256 校验。保留加载过程中新增的隔离标记，并保留索引记录的访问序号。本轮没有引入聚合索引文件，因此第一次访问仍需完成目录扫描；这项消除了扫描中的主线程解析工作，不等同于消除磁盘 I/O。
2. **Android 缓存容量可配**：默认磁盘容量从 32 MiB 提高到 128 MiB。`BrightonAndroidSharedCache.configure(maxStorageBytes: ...)` 可在首次缓存读取/写入前配置 1 MiB–2 GiB 预算。配置对整个进程生效；缓存打开后允许重复相同配置，修改预算返回 `cache_already_initialized`，不替换活动播放器持有的缓存。
3. **Android 连续预取**：一个最多 256 KiB 的预取任务使用一个 `CacheDataSource`、一个 `CacheWriter` 和一个 16 KiB 缓冲区读取缺口。取消不再以每 64 KiB 重新创建 HTTP 请求为代价。设置缓存分片标志后，预取仍按 64 KiB 发布磁盘分片；播放路径继续使用 128 KiB 分片。已有缓存缺口、有限重试仍可能产生多个请求，不承诺每个任务只有一个 HTTP 请求。权限/撤销检查和任务取消继续生效；阻塞中的网络读取仍受既有超时约束。
4. **方向锁保护**：`BrightonVideoPlayer.restoreOrientations` 默认 `null`，播放器不修改宿主的方向策略。需要播放器控制横竖屏或使用 `autoRotate` 时，必须显式传入宿主允许的恢复方向。Flutter 没有读取先前方向锁的公共接口，因此不能默认猜测恢复方向。全屏路由和系统 UI 模式仍正常进入/退出，组件销毁时恢复系统 UI。
5. **双端 Feed 画面适配**：`BrightonIOSFeedPlayback(fit: ...)` 和 `BrightonAndroidFeedPlayback(fit: ...)` 都支持 `BoxFit`，默认保持 `contain`；短视频可选 `cover` 并裁切溢出区域。共用布局拒绝零值、负数、NaN、Infinity 及极端宽高比，回退为 16:9。Android 保留原有纹理挂载确认流程。

连续请求与磁盘分片分别遵循 [Media3 CacheWriter 1.9.2](https://github.com/androidx/media/blob/1.9.2/libraries/datasource/src/main/java/androidx/media3/datasource/cache/CacheWriter.java) 和 [CacheDataSink 1.9.2](https://github.com/androidx/media/blob/1.9.2/libraries/datasource/src/main/java/androidx/media3/datasource/cache/CacheDataSink.java) 的机制。较小磁盘分片有文件系统开销，本项目保留小分片是为了取消后仍可利用已完成数据；本轮没有测量真实设备功耗或端到端速度提升。

## 配置示例

在打开 Android Feed 或使用原生缓存前：

```dart
await BrightonAndroidSharedCache().configure(
  maxStorageBytes: 256 * 1024 * 1024,
);
final playback = BrightonAndroidFeedPlayback(fit: BoxFit.cover);
// iOS: final playback = BrightonIOSFeedPlayback(fit: BoxFit.cover);
```

宿主固定竖屏、全屏视频允许横屏时：

```dart
BrightonVideoPlayer(
  controller: controller,
  restoreOrientations: const [DeviceOrientation.portraitUp],
  // fullscreenOrientations 默认 landscapeLeft / landscapeRight。
)
```

未提供 `restoreOrientations` 时，全屏沿用宿主方向，`autoRotate` 不更改方向锁。这是本轮默认行为调整，依赖播放器自动横屏的调用方需要显式配置。

## 对照原报告仍未完成的内容

| 原报告方向 | 当前状态 |
| --- | --- |
| 1. 默认 MP4 HEAD 在 TLS 握手阶段取消连接 | 未修复；本轮未替换 Dio/HEAD 传输。既有 batch59 失败记录有效。 |
| 2. Android Feed 与 iOS 状态/恢复对齐 | 已补错误上报和即时进度；后续轮次已补 Android 的 `selectionTimeout` / `selectWithin` 共享总预算，详见下节。 |
| 3. Dart 校验、拷贝和索引启动 | 上版已做后台大分片校验、只读零拷贝返回与单块历史复用；本轮补后台索引扫描。聚合索引/按需加载尚未实现。 |
| 4. Android 共享缓存 | 本轮补容量配置及连续缺口预取；逐次读取的权限检查仍保留，未降低撤销校验频率。 |
| 5. 默认缓存检查与冷启动命中 | 上版已并行检查分片、哈希缓存提示键；收尾轮次已补持久哈希提示及启动恢复入口，详见 [收尾评估](optimization-completion-2026-12-02.md)。 |
| 6. 发布包忽略清单 | 上版已补 `.pubignore`；本轮不重复修改。 |
| 7. 宿主方向策略 | 本轮完成默认不接管及显式恢复配置。 |
| 8. Feed UI 扩展 | 本轮补双端 `BoxFit` 及宽高比保护；后续轮次已增加 `BrightonFeedStrings` 和 Feed / 默认单播放器错误界面扩展，见下节。 |
| 9. 低风险边界 | 上版已补过期回环路由回收；收尾轮次已补可选明文请求头限制及媒体/跳转主机白名单，详见收尾评估。 |
| 10. 多缓存引擎收敛与上游版本维护 | 未做架构迁移；仍保留各引擎独立缓存和可选原生 fork。 |
| 11. 格式与公网/真机验收 | Range/原生 Feed 仍以已知长度、强版本验证的 MP4 为主；HLS/DASH Feed、新加坡完整正文及真实设备资源/可见性验收仍未关闭。 |

Android 总切换预算现已补齐；后续优先处理 TLS HEAD 传输的连接所有权，再处理持久缓存提示；UI 文案扩展现已补齐。当前自动化结果不能证明所有平台/网络条件下已达到最优。

## 本轮验证

- 主库 `flutter analyze`、示例 `flutter analyze`：均无问题。
- 主库 `flutter test`：276 项通过，包含新增方向策略测试及 3 项 Feed 布局测试。首次新增方向测试因对持续加载动画调用 `pumpAndSettle` 超时，改用逐帧验证后完整重跑通过。
- 示例 `flutter test`：130 项通过，包含新增 Android 缓存预算与原生错误透传测试。
- Android Gradle `:brighton_native_android:compileDebugKotlin :brighton_native_android:testDebugUnitTest`：编译成功，22 项原生单元测试通过。首次离线执行因缺少 JUnit 缓存失败，联网解析依赖后成功，未修改 Gradle 构建配置。
- 改动 Dart 文件格式校验、`git diff --check`：通过。
- 未运行 TLS 对照、对抗性检查、模拟器集成或真机性能测量；未安装新 APK/IPA。原生 JVM 用例覆盖已有缓存策略/输出校验，不是连续预取 HTTP 请求数的集成实测。


## 继续优化：Android 共享切换预算

在上一轮基础上，Android 原生 Feed 适配器现在与 iOS 一样，在首条视频之后通过 `selectionTimeout` 声明 16 秒媒体工作预算，并实现 `selectWithin`。外层控制器已有的失败恢复只获得剩余预算，250ms 恢复间隔也计入，不会在每次尝试重新获得 16 秒。

会话 `activate(selectionTimeout: ...)` 将队列等待、源初始化、准备和纹理交接计入同一个单调时钟。单次初始化仍受原 12 秒上限约束；超过预算不再启动下一阶段。首次进入保留原初始化策略，直接调用不带预算的 `activate` 仍保持兼容。

到期先撤销原生准备/交接，再等待播放器销毁和租约释放。清理有自己的安全约束，必要的原生控制、在途注册结果和资源释放可能使返回时间超过媒体工作预算；这不是硬性的页面响应截止时间，也不会通过提前返回丢弃仍在使用的原生资源。

交接到期时先读取撤销返回的原生所有权。如果原生已提交但回执未到，先同步 `_active` 再销毁候选，避免下一次带上失效的 `oldPlayerId`。清除旧挂载确认，迟到的准备结果不再写入已回收槽位。

新增 6 项回归覆盖：初始化停滞、准备停滞、交接停滞、原生已提交但回执延迟、适配器预算入口，以及排队耗尽预算时仍先完成旧资源释放。原生 Kotlin 与传输实现未修改，本轮不运行对抗性或模拟器/真机验收。

本次继续优化的验证结果：主库 276 项、示例 136 项测试全部通过；其中 Android Feed 会话与适配器定向用例 29 项通过。根包与示例 `flutter analyze` 均无问题，改动 Dart 文件格式检查及 `git diff --check` 通过。没有把上一轮 Kotlin 单元测试计为本轮重跑结果；没有测量真实设备上的切换速度。


## 继续优化：UI 文案与错误反馈扩展

新增 `BrightonFeedStrings`（通过 `brighton_feed.dart` 和主库导出）及 `BrightonFeedView.strings`。所有 Feed 默认提示可以由宿主注入，包括加载进度线的读屏标签；不指定时保留原中文。改变语言只需要重建视图，不重新打开控制器或更换视频纹理。

新增 `BrightonFeedView.errorBuilder`，覆盖刷新、播放、分页及旧播放器释放失败。通过 `BrightonFeedErrorKind` 区分场景；重试按钮使用已有控制器动作，释放失败时不提供不安全的原地重试。builder 不自动接收底层异常或请求凭证。默认单播放器增加 `ModernUIDelegate.errorTitle`、`retryLabel` 和 `errorBuilder`，原无参调用兼容。

新增回归测试覆盖动态文案更新而不重复请求、缓冲提示和读屏标签保留同一个视频、三种自定义重试动作、释放失败阻止新播放，以及单播放器默认错误文案和自定义 builder 的重试行为。默认中文提示、滑动、拖动和分页保留原有回归验证。

这是 UI 接入能力扩展，不作为网络速度、首帧或真机性能优化的实测证据。TLS 握手连接取消和重启后的完整缓存提示仍未解决。本轮未启动对抗性检查，未修改原生源码或安装新应用。

本轮验证：主库 283 项、示例 136 项测试全部通过（主库新增 7 项）；根包与示例静态分析无问题，改动 Dart 文件格式检查及 `git diff --check` 通过。初次静态分析提示新增测试中两处 if 缺花括号，修正后重新分析通过。原生代码未改，本轮未重复运行 Kotlin / Swift 检查。


## 本轮收尾

用户要求将可以合理优化的事项全部评估，并撤回无收益候选。已完成后续处理：[最终保留、撤回与未解决事项](optimization-completion-2026-12-02.md)。本文件前面的“本轮验证”为各历史轮次的当时结果，最终轮次结果以收尾评估为准。TLS 握手取消仍明确未修复，未用“候选已撤回”冒充缺陷已关闭。
