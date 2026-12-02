# 第九轮原生子批次 A：iOS Texture 新帧与 PTS

日期：2026-11-29。基于上一轮诊断继续实现 T22 的帧输出/取消部分；T21/T22 的完整任务尚未完成。本批同时按用户要求修正 Demo 横屏行为。

## 行为

- 新增本地可选 `brighton_native_avfoundation`，取自发布版本 `video_player_avfoundation` 2.12.5。保留 BSD 许可、作者和原文件 SHA256；使用独立模块、插件类、Pigeon channel 与 platform-view ID。主库仍依赖正式默认后端，未修改 pub cache、未使用 dependency_overrides。
- Demo 只有在 iOS 且 `NATIVE_FRAME_EVIDENCE=true` 时手动选择扩展。普通运行不替换官方 Dart 后端。扩展与 Demo 要求 Flutter >=3.47 / Dart >=3.13、iOS >=15；主库最低声明未变。扩展锁定 `video_player` 2.14.1，隔离使用其 testing-only playerId，升级前必须重新验证；不作为稳定公开原生 API。
- 在实际 Texture `copyPixelBuffer` 回调取得新缓冲区时，记录 AVFoundation 返回的显示 PTS。重复返回旧缓冲区不产生新证据。证据标为 `texture_buffer_provided`，不是屏幕显示确认，也不是 arm 之前的第一帧。
- 关联资源摘要、会话、播放器代次、操作、输出代次及单调票据；新 Seek、输出移除/全屏迁移、后台和销毁会撤销旧证据。原生回调在入口冻结票据，采样途中发生新 arm 时不重新归属旧回调；Dart 在排队 Seek 与输出重新挂载交错时使用最新目标/操作。原生与 Dart 两侧均检查上下文，目标 PTS 容差为 200ms；迟到回调不能覆盖新操作。
- 一次 arm 只采集一帧。Dart 50ms 观察一次，成功、取消或 3 秒窗口后停止；平台调用有时间上限。证据不可用不导致播放器失败。导出最多保留 128 条事件，并报告丢弃数。
- 开启帧诊断时，每个应用内检查在原有操作后额外观察最多 2 秒对应输出，避免立即发起下一次 Seek 而撤销尚未观测的目标帧。位置成功与帧观测分开记录；`allChecksPassed` 仍表示位置/释放结果，不能单独表示所有目标画面通过。新检查耗时包含等待，不能与未启用扩展的耗时直接比较。

接口定义与原生实现说明见 [帧契约](../lib/src/frame_evidence.dart)、[扩展说明](../packages/brighton_native_avfoundation/README.md) 及 [原始来源校验](../packages/brighton_native_avfoundation/UPSTREAM.json)。像素缓冲区接口语义参考 [Apple 文档](https://developer.apple.com/documentation/avfoundation/avplayeritemvideooutput/copypixelbuffer(foritemtime:itemtimefordisplay:))。保留旧接口以与上游实现及 iOS 15 下限一致，未因此声称支持新的原生渲染路线。

## 竖屏修复

旧 Demo 明确配置了 `autoRotate: true`，横向视频初始化后会请求横屏。现在启动锁定 portraitUp，单播关闭自动旋转，单播/Feed 的全屏与退出均显式保持 portraitUp；横向视频使用 contain 等比显示。组件新增可配置 `fullscreenOrientations`，库默认行为保留给其他调用方。

在模拟器中已观察到竖屏启动、进入全屏、退出后仍为竖屏；新增回归验证完整过程中不请求 landscape。模拟器设备窗口也已转回竖屏。

## 原生运行报告

iPhone 18 Pro / iOS 27.0 / ARM64 Simulator，8 秒 H.264/AAC 测试图，分别使用 faststart 与尾部 moov 的 MP4。源为同机 loopback HTTP，保留媒体缓存，不代表公网或业务 CDN。

| 路线 | 原生位置/释放检查 | 逐项新帧观察 | 暂停 Seek PTS | 实际路线 |
| --- | --- | --- | --- | --- |
| Direct | 10/10 | 10/10 | 2000ms / 6000ms | 全部 direct |
| Range proxy | 10/10 | 10/10 | 2000ms / 6000ms | 全部 proxy，无回源 |
| Legacy proxy | 10/10 | 10/10 | 2000ms / 6000ms | 全部 proxy，无回源 |

每条素材分别检查打开、重播、Seek25、Seek75、重进。每次 Seek 记录的资源与会话身份一致，PTS 与目标匹配；打开/重进为新播放器会话。报告的逐项帧证据不因后续手动操作改变，页面级 retained 列表可能还包含检查后的手动事件。

原始报告：[Direct](playback-engine-batch9-native-ios-direct.json)、[Range](playback-engine-batch9-native-ios-range.json)、[Legacy](playback-engine-batch9-native-ios-legacy.json)；[复核摘要](playback-engine-batch9-native-summary.json)。复核工具独立检查帧资源身份、有效时间、目标 PTS 与证据等级，仍输出 `visibleFrameAcceptance=not_evaluated`。

surfaceGeneration 表示 Flutter 输出挂载/生命周期的逻辑代次，不是原生 Surface 或操作系统的显示回执。

`nativeUptimeMs` 与控制器 elapsed 是不同时间域；本批未作时钟映射，不计算可见首帧延迟。PTS 相符不证明画面内容身份或 OS 已显示该帧，`visibleFrameEvidence` 继续为 unavailable。Platform view 不提供本批的帧证据。

## 回归与构建

标准 `bash tool/check.sh` 完整通过：主库 153 项 + Demo 35 项，共 **188 项 Flutter 测试**；15 项真实 HTTP 对照、18 项 Python 测试、主库/Demo 静态检查及格式检查通过。

新增覆盖上下文逐字段拒绝、Seek 目标 PTS、输出移除与取消、错误/缺失后端不影响播放、迟到 arm、解析异常时间、定时观察停止、逐项帧与位置分离、观察中取消、竖屏全屏与恢复。Swift 独立探针验证一帧上限、目标误差、无效/重复票据、迟到撤销与并发捕获；未把受控用例当成真机画面证据。

标准 iOS Simulator Debug 构建、安装、运行成功；iOS 设备 ARM64 Profile（未签名）构建成功；Android ARM64 Profile 构建、签名与架构检查通过。Android 本轮未增加帧后端，也未安装真机。产物路径、校验和与标志见 [产物清单](playback-engine-batch9-native-artifacts.json)。

## 复现

仓库根目录：

```bash
bash tool/create_playback_fixtures.sh
python3 tool/serve_playback_fixtures.py --directory example/build/fixtures --manifest example/build/fixtures/defines.json
```

在另一个终端进入 example：

```bash
flutter run --debug --dart-define-from-file=build/fixtures/defines.json --dart-define=NATIVE_FRAME_EVIDENCE=true
```

进入 Feed，逐路线 Run checks / Copy report。检查过程中保持前台。此配置仅适合同机 Simulator；手机上的 127.0.0.1 不指向开发机。

## 剩余边界

T21 Android Media3 帧事件/共享源，T22 AVFoundation 区间加载/preroll/原生共享源，T23 L3/音频移交均未完成；双端真机、可见首帧、功耗、真实业务资源和 A/B 页面仍未验收。既有公网 Range 超时/回源结论未撤销，不能用本地素材结果替代。下一子批次继续 Android 原生证据路径，之后再接原生共享源与预载。

后续已执行子批次 B：[Android Media3 帧证据与三路线矩阵](playback-engine-batch9-android-validation.md)。本文件保留子批次 A 当时的验证范围和构建记录。
