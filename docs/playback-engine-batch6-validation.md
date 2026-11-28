# 第六轮：iOS 原生编译与应用内自测

日期：2026-11-28。Demo 更新为 0.1.1+2。Android、iOS 均完成原生构建；手机实际执行、Housebell/七牛业务资源和可见首帧/目标帧验收仍未完成。

## 已完成

| 范围 | 本轮行为与证据 |
| --- | --- |
| iOS 原生构建 | 正式发布依赖、CocoaPods 路线下，Pods-Runner 与 Runner 两个工程均 BUILD SUCCEEDED；产出未签名的 iOS ARM64 Profile App |
| iOS 生命周期 | 按 Flutter 的 UIScene 迁移更新 AppDelegate/Info.plist，插件注册进入 didInitializeImplicitFlutterEngine；App framework 的最低系统字段交由 SDK 管理 |
| 最低系统 | 检查 Runner、App.framework、Flutter.framework、video_player_avfoundation.framework 的 Mach-O，均为 iOS、minos 15.0；Runner Info.plist 的 MinimumOSVersion 同为 15.0 |
| 应用内自测 | Feed 顶部 Run checks，按当前路线依次跑每条样本的首次打开、同会话重播、暂停 Seek 25%/75%、重新创建播放器；最多 40 条，每条 5 项；内置 11 条公开样本可执行 55 项 |
| 原生进度证据 | 默认直接调用 VideoPlayerController.position 的异步后端查询；不使用 controller.value.position 的乐观更新作为 Seek 成功依据；位置推进要求至少 120ms，暂停 Seek 位置容差 200ms |
| 取消和释放 | 新增 BrightonFeedActivation.cancelAndWait，等待原生释放屏障；检查可停止，后台/退出取消，迟到查询和 Seek 不能继续播放；释放失败阻止新播放器接管 |
| 报告 | Copy report 中新增 deviceChecks；保留全部计划项、通过/失败/超时/取消/前置失败跳过/notRun、实际结果路线、查询位置和释放状态；全项成功且释放成功才判整轮通过 |
| 小屏 | 自测操作放入 AppBar，统计区域可滚动且限高；320×568 保留可用视频区域，自测期间保留当前视频 widget |
| Android | 构建 0.1.1 ARM64 Profile APK，开发签名校验、包清单、运行库和编入地址检查通过 |
| ADB | 在临时目录校验并运行官方 37.0.3；服务可在 localhost:5038 启动，设备列举命令退出 0；列表为空，未安装应用；系统 SDK 未替换 |

## 自动检查

- 主库 135 项、Demo 26 项标准 Flutter 测试通过，共 **161 项**，较第五轮新增 12 项。
- 新增 10 项自测执行器回归、2 项 Feed 交互回归，覆盖完整计划、乐观 Seek 与真实查询不一致、超时、初始化/查询/Seek 期间取消、迟到错误、释放失败、最后清理失败、播放器同时报错、缺失查询能力及后台停止。
- 主库与 Demo 的 flutter analyze 通过，dart analyze 通过；40 个 Dart 文件格式检查无差异；10 项 Python 测试、15 项真实 HTTP 对照继续通过。
- 使用 Flutter 3.47.5 / Dart 3.13.4 与发布依赖，无源码 dependency_overrides。原生后端继续为 video_player_android 2.13.0、video_player_avfoundation 2.12.5。
- 自测回归中的播放器/进度查询由受控实现提供，用于验证执行和取消契约。没有把这些测试计为手机上的 55 项自测已通过。

## 使用与报告口径

安装 Android 测试包后进入 Feed demo，选择 Direct、Legacy proxy 或 Range proxy，点击 Run checks；完成后 Copy report。各路线单独执行和导出。批量检查会先释放原手动播放会话，再创建一轮报告，从样本 1 向前执行；结束后释放播放器，之后可手动 Reopen。停止或进入后台会中断检查，不自动继续剩余项。

每条 5 项分别是：

| case | 通过条件 |
| --- | --- |
| open | 新播放器准备并 play 后，后端查询的位置推进至少 120ms |
| replay | 同播放器暂停、Seek 0、查询落点、再 play，查询到位置继续推进 |
| seek25 / seek75 | 暂停并发起目标 Seek，后端查询的落点在 200ms 容差内 |
| reopen | 等待旧播放器释放，创建不同的播放器实例，再观察位置推进；缓存默认保留 |

`deviceChecks.runOutcome` 仅在所有计划项通过且最终释放成功时为 passed。前置失败导致的 skipped、取消后的 notRun 都保留在计划分母内。最后一个播放器释放失败时，即使 5/5 操作成功，也不能将整轮记为成功。

`positionEvidence=native_position_query` 表示使用默认后端查询；注入读者会标记 injected_position_reader。`elapsedMs` 包含检查及轮询时间，`timingEvidence=check_duration_including_polling_not_first_frame_latency`。报告的 `visibleFrameEvidence=unavailable`、`seekEvidence=queried_position_only_not_target_frame` 保持明确，原生进度和控制器 ready 不构成可见首帧/目标帧证据。当前 200ms 是进度查询容差，未验证设计中的准确画面落点。

## iOS 构建路径

首次标准构建触发 Swift Package Manager 自动迁移，默认 DerivedData 路径写入失败。随后在隔离配置中选择现有 CocoaPods 路线、指定可写构建/模块缓存目录。`xcodebuild -workspace ...` 对原工程及验证副本均返回 not a workspace file，根因未确认；`-project ... -scheme ...` 可以读取工程。

本轮先单独构建 Pods/Pods.xcodeproj 的 Pods-Runner，再构建 Runner.xcodeproj 的 Runner，两个工程使用相同的 Profile、iphoneos、generic/platform=iOS、BUILD_DIR/SYMROOT/OBJROOT 和可写 DerivedData/module cache；关闭代码签名。两次均成功。未把 workspace 读取失败归为业务代码或 SDK 损坏，也未修改系统权限、全局 Xcode 设置或用户 HOME。

已保存 SDK 自动生成的 UIScene 迁移。Flutter 官方文档说明此迁移从 3.41 起默认启用，Xcode 27 构建的 UIKit App 需要 UIScene；本轮原生构建使用 iOS 27.2 SDK。[官方迁移说明](https://docs.flutter.dev/release/breaking-changes/uiscenedelegate)。最低 Flutter 声明保持原值，旧 SDK/系统的实际兼容回归仍归 T28。

## ADB 与资源状态

本机 SDK 的 ADB 为 37.0.1，启动仍遇到 libunwind compact unwind 错误。官方 37.0.3 的发布说明列有 macOS 27/Apple Silicon 上 _Unwind_Backtrace 崩溃的修复，见 [Android 官方发布说明](https://developer.android.com/tools/releases/platform-tools)。通过官方 repository2-1.xml 获取 Mac 归档及校验值，下载校验后在临时目录运行 37.0.3，没有覆盖原 SDK。

服务使用 `-L tcp:localhost:5038 server nodaemon` 后成功启动；`adb -P 5038 devices -l` 返回空列表，尚未枚举到可测试的手机。USB registry 查询退出 1，未拿到可用产品信息；不能据此断言手机没有连接或授权错误。旧版的 x86_64 尝试返回 Bad CPU type，未更改系统架构支持。

iOS devicectl 查询仍超时，CoreSimulator 服务连接不可用；这不妨碍本次 generic iOS 原生编译成功。未进行模拟器或真机播放。

Housebell 采集器本轮再次返回 Cloudflare 403 challenge，保留现有配置；真实业务 MP4 地址仍未取得。现有 11 条公开功能样本及其 HTTP 检查快照继续保留，未计入至少 12 条 Housebell/七牛样本的验收。

## 产物与剩余门禁

| 产物 | 状态 |
| --- | --- |
| brighton-player-checks-arm64-profile-0.1.1.apk | Android API 24+、ARM64、versionCode 2002；开发签名通过；自测入口及 11 个地址均确认编入 AOT |
| brighton-player-ios-arm64-profile-0.1.1-unsigned.zip | 未签名 Runner.app 的归档，iOS 15+、buildNumber 2；需要有效签名后才能安装，当前未安装 |

文件位于 `example/build/demo`，不随 Git 发布。SHA256、字节数、架构与验收标志见 [第六轮产物清单](playback-engine-batch6-artifacts.json)。第五轮产物及验证记录保持不变。

仍待完成：手机上按三路线执行检查及手动画面/全屏/前后台验证；实际首帧/目标帧、预取收益及功耗/长时滑动；至少 12 条真实业务资源和业务 A/B 工程接入；T21–T23 原生增强、HLS/其他格式和发布灰度。应用内自测入口和编译成功均未将这些门禁勾选。
