演示应用现在固定竖屏：关闭自动横屏，全屏和退出也保持竖屏，视频等比显示。Demo 因本地可选原生扩展要求 Flutter >=3.47 / Dart >=3.13；主库的最低声明保持原值，旧 SDK 兼容仍需 T28 验收。

# brighton_video_player_example

单播放器验证 Demo：样本下拉选择、Auto / Direct / Legacy proxy 路线切换、重新打开同一内容、缓存操作、全屏与控制器耗时事件。每次样本或路线变化都会释放旧控制器；默认不进行完整下载。Legacy proxy 使用现有 `flutter_video_caching`；新增 MP4 通道由 Experimental MP4 range proxy 开关显式选择，未作为默认路线。

本轮正式依赖组合的原生后端要求 Android API 24+、iOS 15+，Demo 的 Podfile 与 Xcode targets 最低版本为 iOS 15，App framework 由 SDK 生成并核对其 Mach-O 最低版本为 15.0。Android 的 Gradle 8.14.4 构建使用 JDK 17；本机 Android Studio 自带的较新 JDK 不一定兼容。业务工程仍支持 iOS 13/14 时，需先单独评估兼容版本，不能直接套用此 Demo 的最低系统设置。

## 单个视频

第 55 批两端普通单播放器更新为构建 2033，配置为 `build/demo/batch55-single-demo.json`。修复取消后的缓存状态串扰，保持原播放策略和竖屏。iOS 离线 EOF 重播仍有未关闭失败，详见[状态隔离与回归报告](../docs/playback-engine-batch55-cache-state-isolation.md)。

第 54 批两端普通单播放器更新为构建 2032，配置为 `build/demo/batch54-single-demo.json`。补齐取消活跃下载后其他等待任务的恢复，保留原并发、优先级和竖屏，详见[下载队列恢复报告](../docs/playback-engine-batch54-cache-queue-recovery.md)。

第 53 批两端普通单播放器更新为构建 2031，配置为 `build/demo/batch53-single-demo.json`。显式取消和删除缓存会立即取消已有下载请求，覆盖分片 GET 尚未收到响应头的情况，详见[连接取消对照报告](../docs/playback-engine-batch53-active-download-cancel.md)。演示保持竖屏，播放策略不变。

第 52 批两端普通单播放器更新为构建 2030，配置为 `build/demo/batch52-single-demo.json`。修复等待 HEAD 时取消预缓存后仍新增任务的问题，保持竖屏及原播放策略，详见[准备取消与验证报告](../docs/playback-engine-batch52-cache-cancellation.md)。

第 51 批两端普通单播放器更新为构建 2029，配置为 `build/demo/batch51-single-demo.json`。MP4 缓存状态改为本地查询，避免慢 HEAD 造成 `CACHE_ERROR`；预缓存尾片范围与播放端对齐。双端通过完整缓存后的源站离线播放、定位、重播和删除检查，详见[缓存状态与尾片修复报告](../docs/playback-engine-batch51-mp4-cache-status.md)。保持竖屏，未执行 Feed 滑动测试。

第 50 批两端普通单播放器构建更新为 2028，配置为 `build/demo/batch50-single-demo.json`，修复缓冲时暂停漏发及默认双击误判。自定义 Flutter 控件请用 `isPlayRequested` 判断用户意图，`isPlaying` 仍表示实际播放；完成后调用 play() 可重播。详见[弱网暂停与恢复报告](../docs/playback-engine-batch50-single-intent-recovery.md)。

2026-12-01 独立单播放器实测见[第 48 批报告](../docs/playback-engine-batch48-single-player-validation.md)。构建 2026 的配置为 `build/demo/batch48-single-demo.json`，默认打开五个公网样本的单播放器；保留原 Feed 构建 2025。第 48 批 Android 包用于复现 PlatformView 黑屏；[第 49 批](../docs/playback-engine-batch49-single-surface-fix.md)将控制器默认输出恢复为 Texture，Android 普通演示升级构建 2027，配置为 `build/demo/batch49-single-demo.json`。iOS 保留原单播放器构建 2026。

```bash
flutter pub get
flutter run --profile --dart-define=VIDEO_URL=https://your-cdn.example/video.mp4 --dart-define=PLAYBACK_STRATEGY=direct
```

`PLAYBACK_STRATEGY` 支持 `auto`、`direct`、`proxy`、`range`。`range` 选择新 MP4 本地通道，仍保留原地址回退；要求本地监听权限。自定义视频不会套用其他视频的封面。

新路线的持久化预缓存要求样本报告携带有效强 ETag；未知版本仅按需读取，不默认持久化。Demo 共享一个有界 loader/cache/proxy，预取与播放窗口均为 256 KiB。更完整的业务授权与 Feed 接入见 [第三轮说明](../docs/playback-engine-batch3-validation.md)。

## Housebell 多样本

2026-11-29 第十一轮已从公开页面接入 15 条真实素材，Android 原生整页滑动/Profile 与后续目标新帧 15/15 通过。页面启动参数增加 `DEMO_START_FEED=true`，视频随页面上下移动并循环播放。顶部图标复制记录，菜单提供数据降级，横向素材等比显示且窗口保持竖屏。详见 [验证与限制](../docs/playback-engine-batch11-housebell-swipe-validation.md)。本机地址清单为 `../housebell-samples.local.urls.json`；页面实际返回 Housebell/IPFS 网关，七牛归属未确认。后续 iOS 批次已修复冷启动供数、旋转素材合成与缓冲恢复，15/15 原生持续播放和后续目标帧通过，详见 [iOS 后续验证](../docs/playback-engine-batch12-ios-cold-start-validation.md)。

快滑第一批的双端取消/最新选择合并、实际手势与公网失败记录见 [快滑验证](../docs/playback-engine-batch13-fast-swipe-validation.md)。演示保持竖屏上下滑动，三槽在后续批次推进。

Housebell 演示现在协商三槽，前后项独立准备，加入有限传输续读与当前选中项重开。暂停/新选择撤销旧恢复，演示继续竖屏上下滑动；详见 [三槽与恢复验证](../docs/playback-engine-batch14-three-slot-recovery-validation.md)。

```bash
# example 目录；需先采集 housebell-samples.local.json
flutter run --profile --dart-define-from-file=../housebell-samples.local.json --dart-define=ANDROID_NATIVE_FEED=true --dart-define=DEMO_START_FEED=true
# iOS 模拟器使用 Debug；Profile 需物理设备
flutter run --debug --dart-define-from-file=../housebell-samples.local.json --dart-define=IOS_NATIVE_FEED=true --dart-define=DEMO_START_FEED=true
```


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

## 后续分批进展与报告复核

第七轮已在 iOS Simulator 安装启动 Demo，三路线公网运行均遇到超时/回源；第八轮补齐单播样本/路线切换的原生释放屏障，并用本地 faststart/尾部 moov MP4 在三路线各通过 10/10 项原生位置检查。第九轮补充固定类别的范围加载诊断。该轮累计 174 项 Flutter 回归通过；模拟器结果仍不替代真机性能和可见首帧。

仓库根目录可复现本地媒体验证：

```bash
bash tool/create_playback_fixtures.sh
python3 tool/serve_playback_fixtures.py --directory example/build/fixtures --manifest example/build/fixtures/defines.json
```

保持服务运行，在另一个终端的 example 目录执行：

```bash
flutter run --debug --dart-define-from-file=build/fixtures/defines.json
```

本地源仅用于同机 iOS Simulator；手机上的 127.0.0.1 不指向开发机。

导出的 JSON 可在仓库根目录复核：

```bash
python3 tool/summarize_playback_report.py /path/to/report.json
```

该工具仅检查 current 轮：保留全量计划、检查实际路线、原生位置查询及释放结果。0 为该报告所选路线全部检查通过，1 为有效报告但未通过，2 为输入无效；不赋予真机/画面/性能证据。新字段 rangeDiagnostics 按共享 loader 在整个 Feed 页存续期间累计，跨路线保留，不能作为单轮独占成本。

后续顺序及缺失条件见 [剩余批次](../docs/playback-engine-remaining-batches.md)。

## iOS 可选帧证据扩展

本轮新增本地实验包 `packages/brighton_native_avfoundation`，来自正式发布的 `video_player_avfoundation` 2.12.5，独立原生命名空间并保留许可/校验信息。默认 Dart 后端仍是官方实现。启用实验路线：

```bash
flutter run --debug --dart-define-from-file=build/fixtures/defines.json --dart-define=NATIVE_FRAME_EVIDENCE=true
```

需要同时运行前面的本地素材服务。只有 iOS Texture 支持帧证据；扩展 SDK 要求与不稳定 API 边界见 [扩展说明](../packages/brighton_native_avfoundation/README.md)。

开启后每条检查会额外观察最多 2 秒对应帧，再继续下一项。原生位置通过和帧是否观察到分别记录：`frameObservation`、`outputFrame`。`allChecksPassed` 仍是位置/释放检查结果；帧缺失不会伪造失败或成功的画面证据。`nativeFrames` 最多保留 128 条并列明丢弃数。各事件含资源/会话/操作/输出代次和真实 PTS；时钟与截图可见性不能混用。

`texture_buffer_provided` 只证明 arm 后的新缓冲区已交给 Texture，不证明 arm 前的第一帧、屏幕实际显示、精确目标画面身份或 visibleVerified。新的检查含观察等待，不适合与未开启扩展的操作耗时直接比较。完整报告见 [本轮原生验证](../docs/playback-engine-batch9-native-validation.md)。


### Android 原生帧诊断（显式开启）

默认使用官方后端。`NATIVE_FRAME_EVIDENCE=true` 在 Android 选择独立 Media3 扩展，在 iOS 选择既有 Texture 扩展。启动、全屏和返回均保持竖屏。

Android 本地矩阵复现（API >=24）：

```bash
# 仓库根目录，生成并启动可控媒体
bash tool/create_playback_fixtures.sh
python3 tool/serve_playback_fixtures.py --directory example/build/fixtures --manifest example/build/fixtures/defines.json
```

另一终端将 Android 设备端口映射到开发机，然后在 example 中运行：

```bash
adb reverse tcp:18765 tcp:18765
flutter test integration_test/android_frame_checks_test.dart -d <android-device-id> --dart-define-from-file=build/fixtures/defines.json --dart-define=NATIVE_FRAME_EVIDENCE=true --reporter expanded
```

测试先检查默认官方后端，再显式开启扩展，运行三路线各 10 项检查。`BRIGHTON_REPORT_JSON=` 输出脱敏报告；测试包卸载前还会保存应用内部进度。去掉上述 define 即为 Demo 默认路线。不要把 `video_frame_about_to_render` 当成画面已渲染，也不要给 `rendered_first_frame` 补写 PTS。详见 [Android 验证记录](../docs/playback-engine-batch9-android-validation.md)。


### Android 原生共享缓存

用 `NATIVE_SHARED_CACHE=true` 进入独立“原生共享缓存”页面。这里的预取和播放共享 Media3 原生缓存，不运行 Dart Feed 预取，也不查询旧缓存适配器。素材需有强 ETag 与 `contentLength`；本地素材服务现在会生成这两个字段。原生页保持竖屏，退出先释放，再恢复单播。

```bash
# 仓库根目录，另开终端保持服务
python3 tool/serve_playback_fixtures.py --directory example/build/fixtures --manifest example/build/fixtures/native-cache-defines.json --port 18766 --native-cache-checks
adb reverse tcp:18766 tcp:18766
# example 目录
flutter run --dart-define-from-file=build/fixtures/native-cache-defines.json --dart-define=NATIVE_SHARED_CACHE=true
flutter test integration_test/android_shared_cache_test.dart -d <android-device-id> --dart-define-from-file=build/fixtures/native-cache-defines.json --dart-define=NATIVE_SHARED_CACHE=true --reporter expanded
```

测试覆盖冷缓存增量读取、跨租约/地址的真实缓存消费、取消、错误响应、权限/版本/到期及竖屏返回。故障注入/服务端计数要求开启 `--native-cache-checks`，仅用于 loopback 测试。默认不开启本实验；它尚未接管现有 Feed 预载。详见 [验证与产物](../docs/playback-engine-batch9-native-cache-validation.md) 和 [原生缓存契约](../packages/brighton_native_android/SHARED_CACHE.md)。


### iOS 区间供数与 preroll

使用 `IOS_RANGE_PREROLL=true` 进入独立“iOS 区间与准备”页。素材必须提供已授权的资源身份、强 ETag 和 `contentLength`；本地素材服务会生成后两项。进程内区间内存由原生预取和实际 AVPlayer 读取共用，不另起 Dart 预取或代理。准备不会自动播放，操作/后台/释放会撤销准备；全程保持竖屏。

```bash
# 仓库根目录，保留该终端服务
python3 tool/serve_playback_fixtures.py --directory example/build/fixtures --manifest example/build/fixtures/ios-range-defines.json --port 18767 --native-cache-checks
# example 目录；下面的 loopback 地址用于同机模拟器
flutter run --dart-define-from-file=build/fixtures/ios-range-defines.json --dart-define=IOS_RANGE_PREROLL=true
flutter test integration_test/ios_range_preroll_test.dart -d <ios-simulator-id> --dart-define-from-file=build/fixtures/ios-range-defines.json --dart-define=IOS_RANGE_PREROLL=true --reporter expanded
```

默认不启用；原有 Feed 三路线保持独立。`准备 25%` 会先暂停、Seek，再做 preroll；完成也不代表画面已显示。集成测试输出 `BRIGHTON_IOS_RANGE_JSON=` 的完整脱敏报告，页面“复制统计”仅是当前统计快照。`--native-cache-checks` 仅在 loopback 测试服务开启故障和媒体请求计数。手机上的 127.0.0.1 不指向开发机；本批没有物理设备验收。

详情见 [iOS 验证与产物](../docs/playback-engine-batch9-ios-range-preroll-validation.md) 和 [原生契约](../packages/brighton_native_avfoundation/RANGE_PREROLL.md)。内存缓存不是磁盘/离线缓存，preroll 也不是原生 L3 接管。


### iOS 原生 Feed 预载（竖屏）

先在仓库根目录启动本地素材服务，再于 example 运行：

```bash
# 仓库根目录，服务保持运行
python3 tool/serve_playback_fixtures.py --directory example/build/fixtures --manifest example/build/fixtures/ios-feed-defines.json --port 18769 --native-cache-checks
# example 目录
flutter run --dart-define-from-file=build/fixtures/ios-feed-defines.json --dart-define=IOS_NATIVE_FEED=true --dart-define=IOS_RANGE_PREROLL=true
```

进入“原生 Feed 预载”，当前项与下一条至多两个原生 player；上下滑动提交选中项。预载槽保持暂停静音，准备后可复用同一 player/item/纹理；未消费目标缓冲区会回滚。暂停撤销待机准备；“降为数据预载”本次页面内关闭 L3，后续选中项需要重新初始化。后台返回不自动播放。退出等待原生释放再恢复单播。页面竖向、视频等比显示。

素材必须提供强 ETag 和已知长度，使用已有本地 faststart/尾部 moov 两素材即可。本轮仍是 iOS 内存缓存原型，不把纹理供帧当作系统显示、硬件音频验收或延迟承诺。契约与证据见 [Feed 原生接口](../packages/brighton_native_avfoundation/FEED_HANDOFF.md) 与 [第十轮验证](../docs/playback-engine-batch10-ios-native-feed-validation.md)。


### Android 原生 Feed 预载（竖屏）

仓库根目录准备本地素材并启动服务，Android 模拟器映射同一端口：

```bash
bash tool/create_playback_fixtures.sh
python3 tool/serve_playback_fixtures.py --directory example/build/fixtures --manifest example/build/fixtures/android-feed-defines.json --port 18771 --native-cache-checks
# 另一个终端
adb reverse tcp:18771 tcp:18771
# example 目录
flutter run --dart-define-from-file=build/fixtures/android-feed-defines.json --dart-define=ANDROID_NATIVE_FEED=true --dart-define=NATIVE_SHARED_CACHE=true
```

进入“原生 Feed 预载”，上下滑动切换选中项。真正完成下一条暂停解码和独立 renderer 首帧后才显示已准备；接管复用同一 player/Surface。暂停、焦点抢占和授权到期停止声音；前台返回不自动播放。菜单中的“降为数据预载”关闭本页 L3，后续选中项释放旧 player 后冷准备。视频等比显示、页面保持竖屏，返回前等待原生释放。

自定义接入使用 `BrightonAndroidFeedView(session: feed)` 挂载选中纹理，它会确认匹配的输出绑定。裸 VideoPlayer 不确认 Feed 输出租约，接管会回滚。该确认、原生渲染前 PTS 与 renderer 首帧分开记录，均不等于 GPU/系统最终显示。见 [原生契约](../packages/brighton_native_android/FEED_HANDOFF.md) 与 [本批记录](../docs/playback-engine-batch10-android-native-feed-validation.md)。

原生 Housebell 演示现共用公开的 Flutter Feed 组件，底部横向拖动定位，首条下拉刷新，接近已加载列表末尾通过 `loadPage` 回调追加。示例按 5 条本地元数据分页；业务接入及生命周期要求见 [接入说明](../docs/flutter-feed-integration.md)。

第 46 批补齐示例的可选外部 `loadPage` 和 `routeObserver`。`MaterialApp` 已注册共用观察器；详情页面覆盖时暂停，返回保持暂停。双端模拟器通过真实公网视频和应用内 HTTP 元数据测试服务验收，覆盖分页失败重试、末页追加、刷新、信息层操作及退出取消/释放。普通演示构建 2025 保持竖屏上下滑动，包和结果见 [本批报告](../docs/playback-engine-batch46-example-host-validation.md)；测试服务不代表已接入业务接口，模拟器结果不替代真机。
