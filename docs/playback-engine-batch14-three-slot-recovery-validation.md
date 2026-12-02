# 三槽预载与供数恢复

日期：2026-11-29。本批让 Housebell 竖屏 Feed 使用至多三个原生播放器，保留前后邻近项，并处理断流后重复下载、选中项加载失败和冷项接管时目标漂移。真实设备的功耗、内存、硬件声音和系统可见帧验收仍未完成。

## 行为与边界

- 两端 `FeedSession.open(maxPlayers: 3)` 协商三槽，SDK 默认仍为双槽。Dart 分配与原生创建入口均检查预算；换出项实际释放后才补新项，释放失败阻断新建。
- 当前项与两个待机项分开保存。前后项各有原生准备回执，准备第二个不会擦掉第一个；切换后保留上一播放器，必要时重新准备同一实例。暂停、后台及降级释放待机项，L3 不可用时退回数据预载。
- 同方向重复滚动不再一帧帧重置预载计时；先准备主要方向，再准备另一邻居。最新选择撤销旧预测及其后续邻居准备。选中任务已经交回结果后，立即调用相邻预载也不会被误判为仍在选择中。
- iOS 按已校验的完整 64KiB 块增量发布缓存，Android 播放写入按 128KiB 分片提交。取消尚未完成的大请求后，完整片段可由同版本、同权限资源复用；未完成片段不作为完整缓存发布。Android `CacheWriter` 可直接跳过已有片段，此时不虚增 `prefetchCachedBytes`。
- 网络连接/短读及指定临时 HTTP 状态至多重试两次，退避 100/200ms；从已接收偏移继续，重新核对强 ETag、长度、Content-Range 和授权。iOS 尚未取得 MP4 文件头证明时从零重取。版本、协议、权限及撤销失败不进入该重试路径。Android 显式关闭 Media3 的额外自动加载重试，避免叠加预算。
- 确认是暂时供数失败时，演示页只为仍选中、仍前台且仍有播放意图的项重开一次，间隔 250ms。新选择、暂停或退出不能被旧重开任务覆盖。失败最终仍会明确提示并保留原有回滚，不把未完成接管写成成功。
- iOS 快速回到刚离开的零点时，先在同一 item 上作一次暂停状态的定位再回到目标，取得新的输出缓冲；不借用已消费的旧纹理。原生播放器/item/纹理复用不等于证明硬件 decoder 内部实例一直未变。
- Android 冷项取得目标输出后先停住等待 Flutter 挂载，再交声音授权；不再在挂载期间向前跑过目标。保留原有 200ms 目标校验、两秒挂载门槛和失败回滚。新增 600ms 延迟挂载实测。
- 整页吸附加快，单元回归要求松手后 400ms 内归位；纹理仍随手指移动，页面继续竖屏上下滑动。快滑记录单独导出页面归位与播放就绪观察时间。

preroll 的暂停状态及取消语义参照 [Apple 原始文档](https://developer.apple.com/documentation/avfoundation/avplayer/preroll(atrate:completionhandler:))；Android 加载重试的实现边界核对了 [Media3 原始实现](https://github.com/androidx/media/blob/release/libraries/exoplayer/src/main/java/androidx/media3/exoplayer/upstream/DefaultLoadErrorHandlingPolicy.java)。准备回调和 Flutter 绑定回执都不等同于系统显示了目标画面。

## 可控故障与原生复核

iOS 新增八项、Android 新增九项。用例实际启动原生播放器并注入临时 503、响应短读及错误 ETag；请求使用每次运行的独立身份，避免缓存命中跳过故障。检查包括：

1. 三个播放器内同时保留两个有效准备项，B/C/A 来回接管复用原 player；中途没有第四个播放器，降级后只剩当前项。
2. 取消大请求后至少 64KiB 完整片段仍可使用，再预取相同前缀不会多发请求。
3. 短读/503 在有限请求内恢复，随后至少 500ms 原生播放进度；错误 ETag 只有一次请求且不能播放。
4. 三次 503 后选中项只重开一次，第四个请求成功；若新手势在重开前选了另一项，原项请求保持三次，最终播放属于新项。
5. 暂停撤销供数恢复，后续请求数保持不变且没有声音授权。
6. Android 另有目标帧停住 600ms 后再挂载，接管仍成功且保留 cold 分类。

原始报告和独立复核：[iOS](playback-engine-batch14-ios-three-slots.json) / [复核](playback-engine-batch14-ios-three-slots-summary.json)，[Android](playback-engine-batch14-android-three-slots.json) / [复核](playback-engine-batch14-android-three-slots-summary.json)。`tool/summarize_three_slot_report.py` 检查完整分母、三槽上限、独立准备、复用身份、暂停/降级、请求次数和输出等级，负例覆盖错误目标、超额重试和迟到声音授权。

本批中途失败保留为 [iOS 初始复用失败](playback-engine-batch14-ios-three-slot-initial-failure.json)、[iOS 恢复测试身份冲突](playback-engine-batch14-ios-recovery-initial-failure.json)和[Android 初始记录](playback-engine-batch14-android-initial-failures.json)。它们分别暴露了零点旧缓冲无法再次取得、测试复用内容身份导致命中缓存、创建入口仍限制两槽、Media3 隐式重试及分片写入配置问题。修正后重新跑完整用例，没有删掉失败分母冒充首次成功。

## Housebell 与回归

真实快滑仍使用 15 条原始 Housebell 视频。每组连续四次上滑、两次下滑，间隔 100/200/300ms；手势之间不等待预载完成。停手后核对最终页、原生进度、目标新输出、迟到响应及返回前释放。两端预算为三槽，独立校验器对旧双槽历史报告仍按原预算检查。

Android 首次真实快滑的[失败记录](playback-engine-batch14-android-fast-initial-failure.json)保留：第三组触发 `target_missed`，没有算作加载成功；据此加入目标帧停住等待挂载的修复与延迟挂载回归。

模拟器 Debug 与公网观察不能作为发布性能或冷缓存 A/B 成绩。冷素材仍可能等待或失败；三槽不保证所有机型都支持三个硬件解码器。长时压力、弱网分布、流量、热量和功耗等门槛继续保持未验收。

## 复现

`tool/serve_playback_fixtures.py --directory example/build/fixtures --manifest example/build/fixtures/batch14-defines.json --port 18782 --native-cache-checks` 提供可控源。Android 模拟器需 `adb reverse tcp:18782 tcp:18782`。

在 `example` 目录运行：

```bash
flutter test integration_test/native_three_slot_test.dart -d <simulator> --dart-define-from-file=build/fixtures/batch14-defines.json
flutter test integration_test/housebell_fast_swipe_test.dart -d <ios-simulator> --dart-define-from-file=../housebell-samples.local.json --dart-define=IOS_NATIVE_FEED=true
flutter test integration_test/housebell_fast_swipe_test.dart -d <android-emulator> --dart-define-from-file=../housebell-samples.local.json --dart-define=ANDROID_NATIVE_FEED=true
```

标准回归为根目录 `bash tool/check.sh`。故障回归配置只用于回归；交付的正常入口包使用原始 Housebell 配置与 `DEMO_START_FEED=true`。


## 后续整合

本批的三槽与区间供数由下一批公开 Flutter Feed 组件接入。进度、信息层、刷新、分页及普通演示包的最终验证见 [第十五批](playback-engine-batch15-flutter-feed-validation.md)。第十五批中，失败项保留在选中页并明确重试，取代旧演示页的失败回跳行为。
