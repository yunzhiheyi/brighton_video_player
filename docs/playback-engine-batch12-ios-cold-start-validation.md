# Housebell iOS 冷启动、首帧与连续播放后续批次

日期：2026-11-29。本批修复 iOS 真实素材冷启动供数、旋转视频及缓冲恢复。15 条原始素材完整竖屏上下滑动通过，保留第十一轮及本批中途失败记录；T22/T23 的真机、系统可见画面、硬件音频和发布性能验收仍未完成。

## 修复与原因

1. Housebell/IPFS 网关对同一 MP4 的非零区间可能返回 `text/plain`。[修复前诊断](playback-engine-batch12-ios-cold-before-fix.json)显示旧校验拒绝有效后续区间，导致首条只供出约 64 KiB、位置为零且无目标纹理。现在必须先实际观察完整 MP4 `ftyp`，再按资源摘要、强 ETag 和总长度绑定证明，才允许该身份的非零 206 文本类型区间。偏移、长度、ETag、编码及 HTML 拒绝规则保持严格，跨权限范围不能借用证明。
2. 播放缺失数据改为至多 1 MiB 网络窗口，兼容重叠请求复用，按 64 KiB 消费者增量响应。完整成功窗口拆为缓存块发布；预取仍为 64 KiB 单位、每任务至多 256 KiB。两条活动连接、32 MiB/512 块缓存预算保持有界，取消中的连接仍计入占用。新增真实 HTTP 请求数、类型覆盖数及固定失败原因诊断。
3. 冷路径在暂停/静音状态完成选中项 preroll 后，再进入原有两秒纹理消费门槛。它没有相邻预载复用，不计成 L3，preroll 回调本身也不计作输出。
4. 第六条 Harbourlights 另有旋转合成问题：原始 URL、区间及完整本地文件在旧纹理后端触发 AVFoundation `-12784`；纯原生 AVPlayer/VideoOutput 对照可以播放，加入原生视频合成后复现。普通 0/90/180/270 度旋转现在使用 video_player 的 `rotationCorrection`/RotatedBox，初始化等待方向元数据；镜像、缩放和错切仍保留原生合成。原始第六条验证为 90 度、展示尺寸 480×848，没有转码或改写素材地址。Pigeon 源文件与两端生成结果一并保留。
5. Feed 关闭系统自动防卡顿等待，使用两秒前向缓冲软提示。缓冲恢复只允许仍有前台/播放意图、有效授权、当前 player 且无接管事务的输出，在至少一秒缓冲或足够片尾数据时继续。暂停、后台、中断和关闭撤销授权，不因迟到数据抢播。系统等待行为见 [Apple 文档](https://developer.apple.com/documentation/avfoundation/avplayer/automaticallywaitstominimizestalling)。

## 真实素材结果

[完整序列](playback-engine-batch12-housebell-ios.json)及[独立复核](playback-engine-batch12-housebell-ios-summary.json)：**15 通过、0 失败、0 未运行**，15/15 接管后的目标新纹理，11 次同 player/纹理 L3 复用。全部原始 URL、强 ETag、长度与[原始采样记录](playback-engine-batch11-housebell-samples-verification.json)一致。上滑、下滑、拖动中的纹理位移、至多两个原生 player 和返回前释放通过。每条要求至少 500ms 原生播放进度，再独立观察匹配操作与目标 PTS 的新输出。

[独立冷启动](playback-engine-batch12-ios-cold-start.json)从首条直接建立 Feed，没有先播放一个对照播放器：接管回执约 9.81 秒，随后约 810ms 观察到 552ms 原生进度。该时间包含公网供数、初始化、解码及测试轮询，是回执观察时间，不是首个系统可见帧延迟；仍有明显等待，后续应继续缩短。直接播放对照及独立区间播放也取得纹理；本次原生位置分别为 521ms、546ms。直接对照保留系统默认等待策略，其测试不承诺持续进度，Feed 与区间路径另有持续播放断言。

第六条另跑[旋转回归](playback-engine-batch12-ios-rotation-regression.json)，冷 Feed、原始直放对照和区间播放三项通过。本批首次完整序列的[中途失败](playback-engine-batch12-housebell-ios-initial-failure.json)仍保留：前五条通过，第六条失败，其后九条未运行，不能删去失败条目当作全量通过。

录屏对应的[第二次完整序列](playback-engine-batch12-housebell-ios-recorded.json)与[复核](playback-engine-batch12-housebell-ios-recorded-summary.json)同样 15/15、11 次 L3。其中第九条快照仍观察到缓冲耗尽：原生 rate 暂为零，播放/声音控制授权仍属于当前项。校验器据暂停/静音和意图核对授权，不把 rate 零误解为授权释放，也不把控制授权写成实际声学输出。该记录不代表整段无卡顿。

首轮 Debug 模拟器全序列记录 583 个 Flutter 帧，构建 P90 5.031ms、栅格 P90 2.387ms，构建超预算四帧、栅格零帧。`PROFILE_FEED` 仅启用采集；运行配置仍是 Debug，采集覆盖供数、检查、报告和手势，不是 Profile 性能门禁或纯滑动专测。

## 回归、构建与交付

- 标准回归 246 项 Flutter（主库 158、Demo 88）、16 项真实 HTTP；格式和静态分析通过。Python 最终为 71 项，包括迟到数据、暂停、类型证明与缓冲期声音授权的负例。
- iOS 原生 Feed 12 项、区间/preroll 9 项、原有路线回归 2 项通过。Direct / Range proxy / Legacy proxy 各 10/10 原生位置与输出检查。见 [Feed](playback-engine-batch12-ios-feed-regression-summary.json)、[区间](playback-engine-batch12-ios-range-regression-summary.json)、[路线](playback-engine-batch12-ios-frame-regression-summary.json)。
- Swift 帧探针、10 组区间契约、7 组保留纹理/旋转检查通过。方向检查拒绝将镜像/缩放/错切误判为纯旋转。
- 可控供数用例先提供 256 KiB，随后六秒只逐秒送一个原始字节，避免误触五秒连接空闲超时，再送出余下数据。测试实际观察缓冲耗尽、恢复后的进度及缓冲。暂停用例独立观察迟到的完整 726,833 字节进入共享缓存，原生位置保持约 2,890ms、rate 为零、静音且无声音授权；不要求暂停的 AVPlayer 继续解码全部缓存。
- 正常 `lib/main.dart` Simulator Debug 构建及无签名设备 Profile/AOT 编译通过，最低 iOS 15。后者仅验证编译，没有部署或物理设备运行。

正常入口演示已安装至 iPhone 18 Pro / iOS 27.0 模拟器，启动直接进入 Housebell Feed，保持 portraitUp。横向素材等比显示，旋转素材正向展示。交付：[模拟器安装包](../example/build/demo/brighton-player-housebell-ios-portrait-batch12-simulator.zip)、[正常入口截图](../example/build/demo/brighton-housebell-ios-batch12-main-portrait.png)、[旋转素材截图](../example/build/demo/brighton-housebell-ios-batch12-rotation-portrait.png)。

[约 56 秒竖屏上下滑动录屏](../example/build/demo/brighton-housebell-ios-batch12-portrait-swipes.mp4)录自实际自动化手势回归，含完整 15 条与反向手势；它不是正常入口包的手动操控录制。原始录屏保留 1206×2622，便于查看的 H.264 导出为 720×1566。录制结束后已恢复正常入口包，交付包不是测试入口。文件大小、SHA256、模式及报告关联见[产物清单](playback-engine-batch12-ios-artifacts.json)。

## 复现

在 example 目录使用本机原始素材配置：

```bash
flutter test integration_test/ios_cold_start_test.dart -d <ios-simulator> --dart-define-from-file=../housebell-samples.local.json
flutter test integration_test/ios_cold_start_test.dart -d <ios-simulator> --dart-define-from-file=../housebell-samples.local.json --dart-define=IOS_COLD_SAMPLE_INDEX=5
flutter test integration_test/housebell_swipe_test.dart -d <ios-simulator> --dart-define-from-file=../housebell-samples.local.json --dart-define=IOS_NATIVE_FEED=true --dart-define=DEMO_START_FEED=true --dart-define=PROFILE_FEED=true
flutter run --debug -d <ios-simulator> --dart-define-from-file=../housebell-samples.local.json --dart-define=IOS_NATIVE_FEED=true --dart-define=DEMO_START_FEED=true
```

根目录 `bash tool/check.sh` 执行标准回归。iOS 本地套件使用 `tool/serve_playback_fixtures.py --native-cache-checks` 生成的两条 fixture 配置；Feed 与区间演示分别设置 `IOS_NATIVE_FEED=true`、`IOS_RANGE_PREROLL=true`。独立复核脚本接受本批对应报告；路线报告数组逐项交给 `summarize_playback_report.summarize`。

尚待完成：公网首条冷启动耗时、弱网及快速反复滑动策略、长时播放/循环与资源压力、真机 decoder/功耗/热量/声学音频、可见目标画面、业务 A/B 和发布性能门槛。现有结果不宣称达到抖音的秒开或零卡顿水平，也不确认七牛供应商归属。
