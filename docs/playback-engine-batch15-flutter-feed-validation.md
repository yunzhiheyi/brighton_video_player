# Flutter 竖屏 Feed 组件整合

2026-11-29。按照“可接入 Flutter 业务的抖音式上下滑动”整合现有插件，覆盖页面手势、播放与三槽预载、进度、信息层、刷新和接口分页。接入方式见 [Flutter Feed 接入说明](flutter-feed-integration.md)。

## 本轮实现

`BrightonFeedView<T>` 和 `BrightonFeedController<T>` 是公开接口，两端可选原生包提供 `BrightonIOSFeedPlayback` / `BrightonAndroidFeedPlayback`。Housebell 演示复用同一组件，保留竖屏整页上下滑动。宿主提供授权视频描述、稳定业务 ID、分页接口回调、Flutter 信息组件即可；组件不绑定房源业务接口。

- API：初次加载与首条下拉刷新；阈值自动分页；游标、hasMore、同请求去重、业务 ID 去重、超时、取消；旧请求的迟到数据/错误不能覆盖刷新结果。分页追加不重开当前播放器。分页失败需明确重试，空/重复页仍声称有下一页时终止自动请求，末尾没有额外的空白播放页。
- 手势：业务信息在每一页内部构建，随视频一起滑动，业务按钮保留自己的点击。进度横向拖动预览，释放只提交一次定位；单击不定位，进度条上的竖向拖动（含先按住再拖）仍翻页。切换、刷新或后台会撤销旧拖动。
- 播放：只服务最新选择；切新项时先撤销旧项声音，新首帧接管后才授权当前声音。失败停留选中页重试。暂停/播放状态下定位分别保持原意图；后台回来保持暂停，刷新也保留暂停意图。控制器替换先等待旧会话关闭，释放失败阻止新会话打开。
- 恢复：临时供数失败仅对仍选中项追加一次恢复；滑走、暂停或关闭撤销旧恢复。失败项暂时排除自动邻居预载，避免滑走后又被反向预载重新请求；明确再次选中/刷新才允许再试。
- Android：起播/用户定位缓存门槛为 250ms，耗尽后的恢复仍等 1000ms，正常缓存窗口仍为 1500–5000ms。当前不足 1000ms 缓冲时推迟邻居预载，优先当前供数。参数含义核对 [Media3 官方文档](https://developer.android.com/reference/androidx/media3/exoplayer/DefaultLoadControl.Builder)。250ms 是缓存时长门槛，不是首帧耗时承诺。

## 验证证据

- `tool/check.sh`：格式、根包/示例静态检查、根包 190 项、示例 110 项、16 项真实 HTTP 检查、87 项 Python 检查及 Swift 策略检查。新增 24 项共享 Feed 控制器/Widget 回归，包含乱序请求、过期恢复、失败邻居隔离、信息按钮、横竖手势、刷新和路由释放；两端新增原生 seek 取消/限位检查计入示例测试。
- 双端三槽与故障恢复：iOS 8/8、Android 9/9。包含双邻居独立准备、前后复用、有限重试、旧恢复撤销、取消保留完整片段、错误版本不重试、暂停、降级；Android 另有冷项目标帧等待挂载。原始报告：[iOS](playback-engine-batch15-ios-three-slots.json)、[Android](playback-engine-batch15-android-three-slots.json)；独立复核：[iOS](playback-engine-batch15-ios-three-slots-summary.json)、[Android](playback-engine-batch15-android-three-slots-summary.json)。
- 共享公开组件双端端到端检查：真实 Housebell 视频，Flutter 信息按钮、游标分页、暂停横拖只 seek 一次、拖动期间原生位置不变、松手后保持暂停、进度条上竖拖换页、播放中定位后原生进度继续、返回首条后明确下拉才刷新、关闭释放。原始报告：[iOS](playback-engine-batch15-ios-component.json)、[Android](playback-engine-batch15-android-component.json)。元数据接口使用可控回调验证协议，未声称调用 Housebell 分页服务。
- Housebell 快滑分别检查 100/200/300ms 三组、每组六次手势，手势间不等待邻居预载。独立复核要求实际手势间隔也满足窗口、最终资源正确、纹理随页面移动、停止后真实原生进度至少前进 500ms、后续目标输出正确、池不超过三、无第二个声音所有者。原始报告：[iOS](playback-engine-batch15-ios-fast-swipes.json)、[Android](playback-engine-batch15-android-fast-swipes.json)；复核：[iOS](playback-engine-batch15-ios-fast-swipes-summary.json)、[Android](playback-engine-batch15-android-fast-swipes-summary.json)。
- 缓冲恢复再预载：共享公开组件在前缀后停供 6 秒，先确认邻居因当前缓冲不足被推迟；当前真实进度恢复后，在原页继续预载，最终取得邻居原生准备回执。证据：[恢复后预载](playback-engine-batch15-preload-resume.json)。复用已有原生进度事件，每推进两秒可重新检查已耗尽的缓冲让路任务；普通加载错误不会借此重启。
- Android 短窗口起播专项：发送可播放约 666ms 的 MP4 前缀，随后停供 6 秒。要求停供结束前 3.5 秒内完成真实原生首帧接管，当前不足一秒时邻居预载被推迟，暂停后无声音授权。证据：[短窗口起播](playback-engine-batch15-android-startup.json)。

最后松手至测试观察到接管完成的记录（毫秒）：

| 环境 | 100ms 组 | 200ms 组 | 300ms 组 |
| --- | ---: | ---: | ---: |
| iOS Debug | 2058 | 346 | 403 |
| Android Profile | 3998 | 855 | 743 |

这些数值包含公网取数、未预载资源的冷准备与测试调度，不能作为纯首帧耗时或跨平台性能排名。尤其 Android 第一组仍有约 4 秒等待；本轮没有宣称全部冷项无等待。

iOS 使用 Debug 模拟器，Android 快滑使用 Profile 模拟器。公网模拟器耗时包含网络、调度和测试观察延迟；首帧原生回执与截图都不代表完成真机性能或系统可见帧验收。冷素材仍可能等待，弱网和低端真机的长期表现仍待验证。

## 发现并修复的问题

1. 子组件初始化同步通知导致父 Demo 在布局中 setState；初始化移到首帧后，控制器替换/卸载关闭也避免同步重入父布局。
2. 原生 Feed 独占播放意图，而 `VideoPlayerController.seekTo` 使用缓存的播放值；定位完成后只在同一个有效选择下重新应用原生授权，避免播放中的 seek 意外暂停。
3. 根据当前页过滤刷新通知会丢失完整手势的结束，返回首条时误触发旧刷新。现在在手势开始时判断刷新资格，并转发整次已准入手势直到结束。新增从首条上滑再返回首条的回归。
4. 已滑走的失败项被反向邻居预载重新打开，使请求数从三增为四；增加失败预载隔离，并在可控故障回归中验证旧资源保持三次请求、新选择正常播放。
5. Android 已有目标输出、约 405ms 数据仍等满 1000ms，导致公网首次初始化超时；降低首次起播/定位门槛，保留耗尽恢复门槛，并用短前缀停供验证。
6. 测试夹具长期复用后达到 128 个统计 tag 上限，后续故障计数缺失；用独立新夹具进程复核。并发编译时 Android 实际手势间隔超出窗口的报告未算快滑通过；单独运行复核。初始失败和无效测量仍保留在 `playback-engine-batch15-*-initial*` / `*-fixture-saturation.json` / `*-host-contention.json` 中。

## 演示交付

普通入口为 `example/lib/main.dart`，构建号 2005，已打开原生 Feed 开关、直接进入 Housebell 视频，继续锁定竖屏；SDK 不强行改变宿主 App 的方向。

- [iOS 模拟器应用 ZIP](../example/build/demo/brighton-housebell-ios-batch15-main-simulator.zip)
- [Android ARM64 Profile APK](../example/build/demo/brighton-housebell-android-batch15-main-arm64-profile.apk)
- [Android 普通包系统触控录屏](../example/build/demo/brighton-housebell-android-batch15-portrait-touch-preview.mp4)
- [竖屏快滑录屏预览](../example/build/demo/brighton-housebell-ios-batch15-portrait-fast-preview.mp4)
- [竖屏进度/刷新/分页录屏](../example/build/demo/brighton-housebell-ios-batch15-portrait-component-preview.mp4)
- [iOS 普通入口截图](../example/build/demo/brighton-housebell-ios-batch15-main-portrait.png)
- [Android 普通入口截图](../example/build/demo/brighton-housebell-android-batch15-main-portrait.png)

Android 普通包录屏直接注入系统触摸事件完成上下滑动与刷新。触控前、上下滑动后、刷新后读取的原生快照确认仍有播放意图且只有当前音频所有者，池上限三：[触控前](playback-engine-batch15-touch-before.json)、[滑动后](playback-engine-batch15-touch-after-swipe-seek.json)、[刷新后](playback-engine-batch15-touch-after-refresh.json)。这是模拟器功能记录，非硬件声音或性能验收。

录屏保留冷加载等待，未加速或拼接替代真实滑动。素材中的横向房源视频按原比例显示，界面和上下滑动始终竖屏。构建散列及环境见 [交付清单](playback-engine-batch15-artifacts.json)。

## 复现

```sh
bash tool/check.sh
cd example
flutter test integration_test/feed_component_test.dart -d DEVICE \
  --dart-define-from-file=../housebell-samples.local.json \
  --dart-define=IOS_NATIVE_FEED=true # Android 使用 ANDROID_NATIVE_FEED=true
flutter test integration_test/housebell_fast_swipe_test.dart -d DEVICE \
  --dart-define-from-file=../housebell-samples.local.json \
  --dart-define=IOS_NATIVE_FEED=true
```

本地故障夹具运行 `tool/serve_playback_fixtures.py --native-cache-checks`，每轮使用新进程或未耗尽的独立 tag 统计空间。Android 设备需将夹具端口 `adb reverse` 到主机。将生成的 manifest 传给 `native_three_slot_test.dart`；`android_feed_startup_test.dart` 需要支持 `startup_stall` 的本轮夹具。`tool/summarize_three_slot_report.py` 与 `tool/summarize_fast_swipe_report.py` 可复核原始报告。

Android 快滑使用 `flutter drive --profile --no-dds --driver=test_driver/integration_driver.dart --target=integration_test/housebell_fast_swipe_test.dart` 加上设备与素材参数。完整报告保存在 `example/build/integration_response_data.json` 的 `fastSwipeReport` 字段中；Profile 控制台只输出有界进度，避免 Android 日志截断整份证据。
