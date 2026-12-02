# 第九轮原生子批次 B：Android Media3 帧证据

日期：2026-11-29。继续 T21 的原生回调与取消部分；T21/T22 整体仍未完成。演示启动、全屏和返回继续保持竖屏。

## 本批行为

新增本地可选 `brighton_native_android`，基于发布的 `video_player_android` 2.13.0 / Media3 1.9.2。原始文件 SHA256、BSD 许可和作者保留。独立 native namespace、插件类、Pigeon channels 与 platform-view ID，未修改 pub cache，也未使用 dependency_overrides。主库依赖与默认官方后端不变；Demo 只在 Android 且 `NATIVE_FRAME_EVIDENCE=true` 时手动切换。插件 native 部分会随 Demo 打包，Dart 后端不自动替换。

扩展要求 Flutter >=3.47 / Dart >=3.13、Android API >=24，锁定 `video_player` 2.14.1。仅隔离的适配器读取 testing-only playerId；升级前必须复核，不作为稳定公开原生 API。来源及改动见 [扩展说明](../packages/brighton_native_android/README.md) 和 [原始文件校验](../packages/brighton_native_android/UPSTREAM.json)。

| 证据 | PTS | 含义与限制 |
| --- | --- | --- |
| `video_frame_about_to_render` | 原生 presentationTimeUs | Media3 即将渲染的帧元数据；目标误差限制 200ms，不是已渲染或 OS 显示确认 |
| `rendered_first_frame` | 不提供 | 首帧实际渲染回调与 elapsed-realtime 时间；不能证明该回调对应 Seek 目标，也不保证每次 Seek 都发生 |
| 既有 iOS `texture_buffer_provided` | 新缓冲区显示 PTS | 新像素缓冲区返回 Flutter，保持原证据等级 |

依据 [VideoFrameMetadataListener](https://developer.android.com/reference/androidx/media3/exoplayer/video/VideoFrameMetadataListener) 与 [AnalyticsListener](https://developer.android.com/reference/androidx/media3/exoplayer/analytics/AnalyticsListener) 的原生契约。禁止将相邻元数据 PTS 拼到首帧渲染回调上。控制器可在一次 arm 接收两种独立事件，每种最多一次；无 PTS 回调不更新 `lastOutputFrame`，不能满足逐项目标 PTS 观察。输出和位置成功分开报告，`allChecksPassed` 仍仅表示原有位置/释放结果。

探针在回调入口冻结票据，原生与 Dart 共同校验资源摘要、会话、播放器代次、操作和逻辑输出代次。新 arm、Seek、输出移除、后台和销毁会撤销旧事件。首帧渲染的原生时间必须严格晚于 arm；同毫秒的歧义事件保守丢弃。探针固定保存最多两条事件，不发送逐帧平台消息。Dart 每 50ms 读取，收到两种事件、取消或 3 秒后停止；读取超时 1 秒，控制器 arm/disarm 等待上限 250ms。证据不可用不影响播放。

页面最多保留 128 条事件并记录丢弃数。报告复核分别统计三种证据，拒绝给首帧回调伪造 PTS、将其当作目标观察、错误资源、重复票据/阶段及可见输出声明；兼容此前 iOS 报告。

## Android 原生运行

本机新建 Pixel 6 / API 35 Google APIs / ARM64 无窗口测试模拟器，使用软件 GPU。通过 Flutter integration_test 实际运行播放器；不依赖模拟平台通道。素材是 8 秒 H.264/AAC 测试图，分别为 faststart 与尾部 moov MP4；开发机 loopback HTTP 经 adb reverse 连接，明文权限仍仅限 localhost，媒体缓存保留。此环境不代表业务 CDN、网络性能或物理手机。

测试首先使用默认官方后端播放、暂停、Seek 并释放，确认可选插件没有该官方播放器实例；随后才显式注册扩展并执行矩阵。

| 路线 | 位置/释放 | 逐项渲染前 PTS | 独立首帧渲染信号 | 实际路线 |
| --- | --- | --- | --- | --- |
| Direct | 10/10 | 10/10 | 9 | 全部 direct |
| Range proxy | 10/10 | 10/10 | 10 | 全部 proxy，无回退 |
| Legacy proxy | 10/10 | 10/10 | 10 | 全部 proxy，无回退 |

每条素材执行打开、重播、暂停 Seek25、暂停 Seek75、重进；Seek 目标分别为 2000ms / 6000ms。30 项均观察到关联当前操作的渲染前目标 PTS。本次保留了 29 条无 PTS 首帧信号（Direct 9、另外两路线各 10），不据此宣称目标画面已显示；缺少该独立回调也不由 PTS 元数据补造。Direct 保留 19 条事件，另外两路线各 20 条，丢弃数均为 0。

原始报告：[Direct](playback-engine-batch9-android-direct.json)、[Range](playback-engine-batch9-android-range.json)、[Legacy](playback-engine-batch9-android-legacy.json)；[独立复核摘要](playback-engine-batch9-android-summary.json)。未执行人工画面内容比对，`visibleFrameAcceptance` 与性能验收继续为 `not_evaluated`。逻辑输出代次不等同于原生 Surface 或显示系统回执；原生 uptime 与 Dart elapsed 无时钟映射，不用于计算可见首帧延迟。

## 回归与产物

标准 `bash tool/check.sh`：主库 155 项 + Demo 39 项，共 194 项 Flutter 单元/组件回归通过；主库/Demo 静态分析、格式、15 项真实 HTTP 对照、23 项 Python 测试及 Swift 探针通过。Android JVM 探针 7 项覆盖阶段分离、无伪造 PTS、旧时间、旧票据/取消、目标容差、无效输入与并发捕获。另有 2 项 Android 实际集成测试：默认共存、三路线矩阵。

新增回归明确验证：无 PTS 回调不会满足或覆盖 PTS 观察、每阶段一次、仅有元数据时按时停止、Android 适配器拒绝 iOS 证据及伪造 renderer PTS、取消后的迟到读取被丢弃。此前三份 iOS 原始报告通过更新后的复核器，iOS 原生代码本批未变；本批未重做 iOS UI 运行验收。

Android native lint（不使用 baseline）及 JVM 测试通过。Android ARM64 Profile 分别构建显式启用与默认关闭扩展的竖屏版本，签名与架构检查见 [产物清单](playback-engine-batch9-android-artifacts.json)。按 `--split-per-abi --target-platform android-arm64` 生成的两份包均只含 arm64-v8a，签名为开发 debug keystore。ABI 分包将源构建号 2 编码为 APK versionCode 2002，versionName 仍为 0.1.1。启用包的 Dart AOT 中包含帧诊断通道，默认包中不含该通道。Profile 包未安装物理手机。既有 Gradle/AGP/Kotlin 版本升级提示仍存在，本批未通过跳过校验参数隐藏提示。

## 复现

先按 [Demo 说明](../example/README.md) 生成和启动本地素材服务，执行端口反向映射。在 example 目录运行：

```bash
adb reverse tcp:18765 tcp:18765
flutter test integration_test/android_frame_checks_test.dart -d <android-device-id> --dart-define-from-file=build/fixtures/defines.json --dart-define=NATIVE_FRAME_EVIDENCE=true --reporter expanded
```

测试输出 `BRIGHTON_REPORT_JSON=` 的完整脱敏报告；应用内部也逐路线保存进度，但 Flutter 测试退出会卸载测试包，因此保留主机日志。普通 Demo 使用 `flutter run`，附同样素材 define；不传 `NATIVE_FRAME_EVIDENCE` 时使用默认官方后端。

安装包可从 example 构建（默认包省略最后一个 define）：

```bash
flutter build apk --profile --split-per-abi --target-platform android-arm64 --dart-define-from-file=build/fixtures/defines.json --dart-define=NATIVE_FRAME_EVIDENCE=true
```

原生探针及 lint 可从 example/android 运行：

```bash
./gradlew :brighton_native_android:lintDebug :brighton_native_android:testDebugUnitTest --tests dev.brighton.videoplayer.BrightonFrameProbeTest
```

## 下一步

T21 的原生共享 DataSource/缓存，T22 的 AVFoundation 区间加载/preroll 与原生共享源仍待开发。之后推进 T23 L3 接管；业务 A/B 页面、至少 12 条业务素材、双端物理设备、可见目标画面、内存/功耗/长时间滑动及发布门禁仍待验收。此前公网 Range 超时/回源结论没有撤销，不能被本地矩阵替代。
