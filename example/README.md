# brighton_video_player_example

单播放器验证 Demo：样本下拉选择、Auto / Direct / Legacy proxy 路线切换、重新打开同一内容、缓存操作、全屏与控制器耗时事件。每次样本或路线变化都会释放旧控制器；默认不进行完整下载。Legacy proxy 使用现有 `flutter_video_caching`；新增 MP4 通道由 Experimental MP4 range proxy 开关显式选择，未作为默认路线。

本轮正式依赖组合的原生后端要求 Android API 24+、iOS 15+，Demo 的 Podfile 与 Xcode targets 最低版本为 iOS 15，App framework 由 SDK 生成并核对其 Mach-O 最低版本为 15.0。Android 的 Gradle 8.14.4 构建使用 JDK 17；本机 Android Studio 自带的较新 JDK 不一定兼容。业务工程仍支持 iOS 13/14 时，需先单独评估兼容版本，不能直接套用此 Demo 的最低系统设置。

## 单个视频

```bash
flutter pub get
flutter run --profile --dart-define=VIDEO_URL=https://your-cdn.example/video.mp4 --dart-define=PLAYBACK_STRATEGY=direct
```

`PLAYBACK_STRATEGY` 支持 `auto`、`direct`、`proxy`、`range`。`range` 选择新 MP4 本地通道，仍保留原地址回退；要求本地监听权限。自定义视频不会套用其他视频的封面。

新路线的持久化预缓存要求样本报告携带有效强 ETag；未知版本仅按需读取，不默认持久化。Demo 共享一个有界 loader/cache/proxy，预取与播放窗口均为 256 KiB。更完整的业务授权与 Feed 接入见 [第三轮说明](../docs/playback-engine-batch3-validation.md)。

## Housebell 多样本

在仓库根目录执行：

```bash
python3 tool/collect_housebell_samples.py --verify --count 15 --minimum 12
cd example
flutter pub get
flutter run --profile --dart-define-from-file=../housebell-samples.local.json
```

采集器只读取公开页面中实际出现的媒体地址，包括 Nuxt JSON 引用、原生 video/source 和 JSON-LD；不猜测 URL。每条候选最多读取 64 KiB，校验 `206`、`Content-Range`、实际响应长度和 MP4 `ftyp`。不足 12 条时退出失败，并保留已有的样本配置；报告会记录候选和失败原因。网页结构变化时可能需要更新解析器。

可使用已保存的网页源码：

```bash
python3 tool/collect_housebell_samples.py --html /path/to/saved-page.html --verify --count 15 --minimum 12
```

`housebell-samples.local.json` 供 Flutter 编译参数读取；`housebell-samples.local.report.json` 保留检查信息。两者已排除在 Git 外，以免提交带时效签名的地址。CDN 域名本身不证明供应商，报告默认标记为 unknown；七牛存储/CDN 配置需单独核对。

网页读取失败时，报告的 `collectionStatus=page_read_failed`，`failure.kind` 区分 `cloudflare_challenge` 与其他读取错误；HTTP 失败会保留状态码。已有样本配置保持不变。遇到站点验证页时，可正常浏览公开页面并保存网页源码，再使用 `--html`；采集器不会绕过验证。

## 公开 MP4 功能样本

Housebell 样本采集受阻期间，可在 example 目录运行：

```bash
flutter run --profile --dart-define-from-file=samples/public-mp4-smoke.json
```

配置包含 Google Cast 官方示例的 9 条 MP4 和 Flutter 官方示例的 bee/butterfly，共 11 个不同地址。2026-11-28 对每条进行了最多 64 KiB 的真实 HTTPS 探测，全部通过 206、Content-Range、实际长度与 MP4 ftyp 校验，均取得强 ETag。来源与响应证据见 [公开样本验证快照](../docs/public-mp4-smoke-verification.json)。

这组配置用于单播、Feed 切换、预取、重进和 Seek 的功能验证。它们不属于 Housebell/七牛，HTTP 探测也没有验证原生解码或首帧；业务 CDN 验收仍要求另行采集真实样本。ETag 是本次探测快照，源内容变化时需要重新验证配置。

构建 ARM64 Profile 测试包：

```bash
flutter build apk --profile --target-platform android-arm64 --split-per-abi --dart-define-from-file=samples/public-mp4-smoke.json
```

标准输出为 `build/app/outputs/flutter-apk/app-arm64-v8a-profile.apk`。第五轮已成功构建并核对开发签名、ARM64 清单、运行库及编入样本；尚未完成真机安装/播放，产物信息见 [验证记录](../docs/playback-engine-batch5-validation.md)。

## iOS 模拟器

模拟器使用 Debug 构建。在 example 目录可通过 `flutter run --debug --dart-define-from-file=samples/public-mp4-smoke.json` 运行。

本机已准备 ARM64 Simulator 应用 `build/demo/ios-simulator/Runner.app`；在仓库根目录执行 `zsh tool/run_ios_simulator.command` 可选择可用 iPhone、启动、安装并打开 Demo。也可将其他 Simulator `.app` 路径作为第一个参数，或用 `SIMULATOR_UDID` 指定设备。归档 `build/demo/brighton-player-ios-arm64-simulator-0.1.1.zip` 中包含相同脚本与应用，解压后可双击脚本。

2026-11-28 已完成模拟器编译和平台检查，当前会话连接 CoreSimulatorService 失败，尚未安装和运行；启动及播放结果仍待验证。见 [模拟器验证记录](../docs/playback-engine-ios-simulator-validation.md)。

## 对照口径

先选同一内容，分别运行 Direct、Legacy proxy 和 Range proxy。`Reopen same video` 创建新控制器并保留已有缓存；`Remove cache` 只清除所选适配器的当前资源缓存，进程、连接和 CDN 状态需另记。记录首次打开、缓存后进入、重播、连续 Seek、前后台与退出；路线切换不会自动重置缓存。

## Feed 交互 Demo

单播放器下方点击 `Feed demo`，进入相同样本列表的竖向 Feed。入口会等待单播放器释放，返回时等待 Feed 释放，再恢复原样本及原播放意图。双方共用同一个有界 Range loader/cache/proxy；每个播放器拥有自己的可撤销代理路由。

| 操作 | 验证内容 |
| --- | --- |
| 上下滑动 / Previous / Next | 切换与反向；正在准备的旧激活可立即取消 |
| Reopen | 创建同内容的新播放器，保留媒体缓存 |
| Replay | 同一播放器从零重播；不增加激活次数 |
| Seek 25% / Seek 75% | 当前视频的目标时间调用；准确目标帧仍需真机确认 |
| Direct / Legacy proxy / Range proxy | 关闭旧会话后切换路线；分别保留各轮报告 |
| 后台 / 前台 | 暂停已播放内容；取消尚未完成的准备；恢复原播放意图 |
| Copy report | 将当前轮及最近 5 轮对照记录复制为 JSON |

Direct/Legacy 对照不会启动新引擎的 L2 预取。Range 路线在样本具有可持久化版本、缓存可用时预取下一条的一窗；未知版本不做无效预取。界面显示的是 Controller ready 的 P50/P95，真实首帧证据标为 unavailable。

退出或切换时若旧播放器释放失败/超时，会保留失败状态并阻止新播放器接管；返回单播也不会继续创建新播放器。报告中的 `releaseStatus` 保留此结果。

## 安装后直接运行检查

0.1.1 的 Feed 顶部新增 Run checks。选择 Direct、Legacy proxy 或 Range proxy 后，运行当前路线的检查，完成后 Copy report；各路线分别执行。内置 11 条公开 MP4，每条 5 项，共 55 项：打开、同会话重播、暂停 Seek 25%/75%、重新创建播放器。单轮最多检查前 40 条。

执行期间保留视频输出，暂停手动切换；Stop checks、后台和退出会取消剩余操作。结束后释放播放器，可以 Reopen 恢复手动验证。缓存默认保留，检查耗时包含轮询，不作为冷启动或可见首帧成绩。

JSON 的 `current.deviceChecks` 保留 planned、passed、failed、timedOut、cancelled、skipped、notRun、runOutcome、releaseStatus 与逐条记录。默认查询原生 position；暂停 Seek 的位置容差是 200ms，进度推进至少 120ms。整轮通过还要求最终释放成功。`visibleFrameEvidence` 继续标记 unavailable，准确目标帧、全屏和前后台输出仍需实际手机验证。

本轮已通过执行器/界面回归并完成双端构建，尚未在手机上执行这些 55 项。iOS 产物未签名，需要有效签名后安装。细节见 [第六轮验证记录](../docs/playback-engine-batch6-validation.md)。

## JSON 报告口径

| 字段 | 含义 |
| --- | --- |
| `activations.requested` | 通过源前置检查并生成句柄的激活请求总数；业务描述解析和调用前的鉴权拒绝需由业务层另记 |
| `ready / cancelled / failed / timedOut / pending` | 互斥终态及未完成数；取消、失败、超时和待完成均保留在全请求分母中 |
| `readyRateAllRequests` | Controller ready 数除以全部激活请求；无请求时为 null |
| `deactivatedAfterReady` | 已成功准备的会话后来退出/换片；不重复计为激活取消 |
| `controllerReadyLatencyMs` | 最近最多 256 条 ready 样本的 nearest-rank P50/P95/max，含样本数及窗口声明 |
| `retainedRecords` | 最近最多 256 个请求的明细；总数不受明细窗口限制；记录 ready 时实际直连/代理路线 |
| `prefetch.observedBodyBytes` | 由当前协调器发起的预取操作收到的媒体体字节，含取消前部分；共享请求只归属发起者 |
| `prefetch.consumedCacheBytes` | 共享 loader 上与当前资源、已跟踪预取窗口相交的 cacheHit 读取字节；同一受跟踪记录内区间去重；在途共享收益另记 |
| `prefetch.consumptionTrackingTruncated` | 最多跟踪 32 个资源、每资源 128 个区间；超限时消费统计作为已观测下界保留 |
| `requestedRoute / routeAtReady / activePlayer` | 分开记录所选路线、ready 时路线与当前播放器状态，便于识别回源 |
| `previousRuns / historyRetention` | 最近 5 轮路线对照与已丢弃轮数；缓存默认保留 |

导出内容使用资源摘要，不记录 URL、签名、鉴权头或异常原文。媒体体字节不含 socket/TLS 开销；Dart 缓存读取不等同于原生解码、提交帧或可见首帧。详细证据见 [第四轮验证记录](../docs/playback-engine-batch4-validation.md)。

当前诊断是原生初始化/进度/Seek 调用证据，HTTP 探测首字节也不是可见首帧。Android/iOS 真机测量后才能判断首播是否更快。

截至第五轮（2026-11-28），正式发布依赖下的 149 项标准 Flutter 测试、15 项本地真实 HTTP 对照和 10 项采集器测试已通过。Housebell 原始 HTML 返回 Cloudflare 403 验证页，尚未产出或验证 12 条真实视频地址；Android/iOS 真机播放尚未验收。详见 [第五轮验证记录](../docs/playback-engine-batch5-validation.md)。
