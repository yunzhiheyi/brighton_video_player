# 快滑第一批：取消旧等待与最新选择抢占

日期：2026-11-29。本批继续使用双槽，先解决过期初始化、准备和数据预取占住串行队列的问题。Housebell 演示保持竖屏整页上下滑动。三槽、方向自适应预载和公网失败恢复仍属后续批次。

## 实现

- 两端原生 Feed 共用 `FeedWorkQueue`：至多一个运行任务和一个可替换的待执行任务。连续选择只留下最后一项；预测不能中断尚未完成的用户选择。
- 新选择立即撤销旧任务的初始化、prepare 或数据预取等待，不再等旧初始化的 12 秒超时。取消后仍等待播放器及资源租约实际释放，再创建替代项；释放失败继续阻止新建。
- 暂停、后台、关闭和原生控制撤销同样取消等待。下一次调度排在已有控制命令之后，迟到响应没有重新取得播放权限的机会。
- 如果旧任务连执行都尚未开始，取消会同时作废它预留的队列位置，防止“选择 → 暂停 → 新选择”同一轮提交时，新选择借用旧位置越过暂停清理。新增专门的控制顺序回归，并再次运行双端原生及真实快滑检查。
- iOS 原生创建先交回 player 句柄，轨道/时长/输出配置异步继续，让 Dart 能释放尚未初始化完成的播放器。原有事件桥仍负责订阅前事件缓存。
- 接管事务继续等待原生提交/回滚回执后核对所有权；保留资源、代次、目标 PTS、单声音授权及双槽预算校验。没有为了提前返回而跳过释放或提交确认。
- 导出增加 `pendingWorkCount`、`work_superseded` 和 `initialization_cancelled/cancelToReleaseMs`，不导出 URL、授权头或控制令牌。

## 验证口径

可控原生用例让旧源在收到请求后故意延迟响应头三秒，确认旧任务实际卡在供数阶段，再分别执行新选择、用新选择打断预测、暂停。最新操作必须在两秒内完成，旧播放器释放在 1.5 秒内确认；C/D 中间选择不得创建播放器，晚到的旧源不得提交。

iOS 三个抢占场景通过：预测抢占 169ms / 释放 4ms，选择抢占 240ms / 释放 3ms，暂停 73ms / 释放 2ms。完整原生 Feed 15 项通过，见 [原始报告](playback-engine-batch13-ios-feed-regression.json)、[Feed 复核](playback-engine-batch13-ios-feed-regression-summary.json)及[抢占复核](playback-engine-batch13-ios-preemption-summary.json)。这些是本地可控源的观察时间，不是公网视频秒开成绩。

Android 完整原生 Feed 17 项通过；三个抢占场景分别为 273/272/73ms，释放为 11/2/3ms。见 [原始报告](playback-engine-batch13-android-feed-regression.json)、[Feed 复核](playback-engine-batch13-android-feed-regression-summary.json)及[抢占复核](playback-engine-batch13-android-preemption-summary.json)。首次命令漏开演示开关，16 个原生场景通过、页面入口用例失败，保留[记录](playback-engine-batch13-android-native-missing-demo-flag.json)；启用 `ANDROID_NATIVE_FEED=true` 后完整通过。

标准检查：主库 165 项、Demo 98 项 Flutter 测试，16 项真实 HTTP，81 项 Python，Swift 帧探针、10 组区间契约及 7 组保留纹理/旋转检查通过；格式、两级静态分析通过。Demo 曾在高负载下有一个短超时用例失败，单独及全量重跑通过。

Housebell 快滑测试使用实际演示页面，连续四次上滑、两次下滑，手势间隔分别为 100/200/300ms，手势之间不等待预载完成。停手后核对最终页素材、至少 500ms 原生进度、匹配目标的新输出帧及两次原生所有权快照；返回前确认释放。测试使用原生 position 查询，不能用 Dart 控制器缓存位置替代。

[最初测试误报](playback-engine-batch13-ios-fast-initial-failures.json)保留：原生已经正确选中并播放，测试错误等待控制器缓存位置。修正测试后的[公网失败记录](playback-engine-batch13-ios-fast-network-failures.json)也保留：200ms 场景通过，100ms 场景在首条准备阶段失败，300ms 场景最终选中项因 `range_incomplete` 失败。它们没有被归为抢占成功，也不删除失败分母；公网供数仍是后续连续播放优化项。

随后独立完整重跑 iOS 三组通过，共 18 次手势，见[原始快滑报告](playback-engine-batch13-ios-fast-swipes.json)及[独立复核](playback-engine-batch13-ios-fast-swipes-summary.json)。实际间隔分别约 112–117/213–222/313–321ms；停手到就绪的测试观察为 2,167/800/816ms，原生进度均超过 500ms、最终目标均为第 3 条。首组仍有约两秒等待，不能写成零卡顿。每组起点等待首条可播，连续手势内部不等待相邻预载；进程内缓存和公网状态未控制，不作冷缓存或发布性能比较。

Android 首次快滑三组已经取得目标输出，但报告读取被系统剪贴板前台限制拒绝，因此[该次导出失败](playback-engine-batch13-android-fast-export-failures.json)仍记失败；测试修正为等待新导出，运行前收起模拟器通知栏并恢复应用前台。

Android 完整重跑三组同样通过，见[原始报告](playback-engine-batch13-android-fast-swipes.json)与[独立复核](playback-engine-batch13-android-fast-swipes-summary.json)。停手到就绪观察为 4,186/832/782ms，最终目标正确、持续进度及新输出通过。两端真实快滑均为 Debug 模拟器测试，不是 Profile 性能验收。

控制顺序收尾前，正常 `lib/main.dart` 入口的 iOS 15 条完整序列再次通过，见[报告](playback-engine-batch13-housebell-ios.json)与[复核](playback-engine-batch13-housebell-ios-summary.json)。该全序列在每次手势前允许等待预载，验证素材兼容与正常路线；快滑测试单独验证不等待预载的连续手势，二者口径不同。控制顺序收尾后已再次完成双端原生 32 项及真实快滑六组检查，快滑报告和录屏以最终版本为准；此前通过报告以 `before-control-ordering` 后缀保留。

## 演示与复现

两端已恢复正常 `lib/main.dart` 入口，直接打开 15 条 Housebell 的竖屏 Feed。iOS Simulator Debug [安装包](../example/build/demo/brighton-player-housebell-ios-portrait-batch13-simulator.zip)及[画面](../example/build/demo/brighton-housebell-ios-batch13-main-portrait.png)，Android ARM64 Profile [APK](../example/build/demo/brighton-player-housebell-android-portrait-batch13-profile.apk)及[画面](../example/build/demo/brighton-housebell-android-batch13-main-portrait.png)均已安装启动。Android 为 0.1.1+2003，minSdk 24；iOS 最低 15，本批没有设备签名部署。

iOS 正常包首次启动也观察到接管 unavailable，保留[截图](../example/build/demo/brighton-housebell-ios-batch13-main-initial-unavailable.png)；该次没有采集到具体原生原因，不能直接归因为网络或快滑。重新启动同一个正常包后，观察到首条实际视频和准备完成。冷路径的稳定性仍需继续处理。Android 最终正常包的首次打开也出现切换失败，保留[截图](../example/build/demo/brighton-housebell-android-batch13-main-initial-unavailable.png)；点击页面重试后观察到实际视频播放及准备完成；完整测试通过不意味着每次公网启动都成功。

[24 秒竖屏快滑录屏](../example/build/demo/brighton-housebell-ios-batch13-portrait-fast-final-preview.mp4)对应 iOS 三组完整快滑通过的自动化实际手势，含等待和切换中的空白页；没有剪去等待来宣称秒开。它使用测试入口的实际 Feed 页面，交付安装包使用正常入口。原始录屏 1206×2622，预览 720×1566。产物大小、SHA256、报告与生产代码关联见[清单](playback-engine-batch13-artifacts.json)。

在 `example` 目录复现真实快滑，选择对应平台标志：

```bash
flutter test integration_test/housebell_fast_swipe_test.dart -d <ios-simulator> --dart-define-from-file=../housebell-samples.local.json --dart-define=IOS_NATIVE_FEED=true
flutter test integration_test/housebell_fast_swipe_test.dart -d <android-emulator> --dart-define-from-file=../housebell-samples.local.json --dart-define=ANDROID_NATIVE_FEED=true
```

可控源使用 `tool/serve_playback_fixtures.py --native-cache-checks` 生成配置，再运行 `ios_native_feed_test.dart` / `android_native_feed_test.dart` 并开启对应 Feed 标志。Android 模拟器需反向映射 fixture 端口、保持应用前台并收起通知栏，才能读取复制的报告。独立复核使用 `tool/summarize_feed_preemption_report.py <native-report>` 和 `tool/summarize_fast_swipe_report.py <burst-report> --samples docs/playback-engine-batch11-housebell-samples-verification.json`。

## 后续范围

继续推进三槽池与按滑动方向/速度的预载预算，同时缩短真实素材冷启动并处理公网失败恢复。实际可见目标画面、硬件音频、双端真机、长时资源/功耗及发布性能门槛保持未验收；原生输出回调不等于系统已经显示目标画面。用户补充的日志膨胀信息保留，本批没有扩大为日志治理。
