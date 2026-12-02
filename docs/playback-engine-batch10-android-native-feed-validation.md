# 第十轮 Android 子批次：原生 Feed 与 L3 接管原型

日期：2026-11-29。本批推进 T21/T23 的 Android 待机播放器、Surface 接管和原生音频焦点事务，与上一批 iOS 原型分别启用。默认官方后端和原有 Dart Feed 保留；演示继续保持竖屏。

T21/T22/T23 仍是部分实现。双端原型和模拟器运行不代表业务、可见画面、硬件音频、资源或性能总验收已完成。

## 实现

- `ANDROID_NATIVE_FEED=true` 独立开关、“原生 Feed 预载”入口。打开前等待单播关闭，返回前等待所有 Feed player 和源租约释放；释放失败阻止创建替代播放器。
- 单 engine 原生独占 Feed 租约，当前与预测下一条至多两个 player。只接受授权、强 ETag、已知长度的 MP4 原生共享缓存源；匹配权限/内容版本/码流、ETag、长度、默认轨道和目标。新签名地址可以匹配同一资源，旧租约的访问授权仍需有效。
- standby 保留同一 ExoPlayer、已准备 MediaItem/内部 MediaSource、decoder、SurfaceProducer 纹理和有效 Surface，暂停且 volume=0；构造时关闭每个 Feed player 的自动音频焦点，统一由协调器处理。
- L3 准备必须有 STATE_READY、稳定的 item 身份与暂停目标位置、目标 metadata PTS，以及实际 Surface 的独立 renderer 首帧。输出 epoch/Surface 代次隔离旧回调，renderer 事件没有 PTS。源/输出准备不冒充可见首帧。
- 提交前重新取得并核对 producer 的当前 Surface，复核源权限、item/目标、输出代次和准备状态。A 先暂停/静音并核对控制状态；B 的既有纹理由 `BrightonAndroidFeedView` 挂载，确认精确 player/texture/Surface 代次。匹配输出与挂载确认齐备后，原生检查焦点授予再按最终意图放行 B。随后关闭 A，再准备下一条。
- 缺少匹配挂载、Surface/目标/准备失效、焦点失败，或两秒内不能接管时，回滚到仍可用且意图允许的 A。新选择/暂停/关闭撤销旧操作。Surface 生命周期变化撤销对应准备，选中 Surface 丢失会暂停和撤销控制；销毁后的 Surface 回调直接忽略。
- Android Activity/焦点丢失、授权到期会停止已缓冲/解码内容并释放焦点。原生撤销增加独立 `controlRevision`，之前已排队的旧请求会被拒绝；Dart 处理原生推送及 stale-control 回复，旧操作不能刷新权限后自行重试。焦点/前台恢复保持暂停，明确用户播放才可继续。视频完成释放焦点，同时保留下一条应播放的用户意图。
- 低 RAM/打开时省电模式、显式关闭、内存通知或 decoder 错误可以关闭本次 Feed 的深预载。数据路径先释放旧 player，再创建一个当前 player 冷准备，不依赖 standby decoder；有界数据窗不保证已经覆盖全部解码依赖。
- Feed 每个 player 配置 2 MiB target buffer、1–5 秒加载时间阈值（起播 250ms / 重缓冲 500ms，关闭 time-over-size 优先）。这是加载/allocator 阈值，不是总 decoder/GPU 内存上限。当前播放缓冲不足时延后深预载；页面使用 120ms 稳定方向窗口。完整网络优先级、动态电量/热压和硬件资源调度仍待验证。

使用及限制见 [Android Feed 契约](../packages/brighton_native_android/FEED_HANDOFF.md)、[Dart adapter](../packages/brighton_native_android/lib/feed_session.dart)、[原生协调器](../packages/brighton_native_android/android/src/main/kotlin/dev/brighton/videoplayer/BrightonFeedCoordinator.kt)。缓存继续使用上一批同一个进程级 Media3 SimpleCache/工厂，32 MiB 磁盘 LRU；没有另建 Dart 预取副本，也没有在接管时重建 MediaItem/player。

依据官方 [renderer 首帧契约](https://developer.android.com/reference/androidx/media3/common/Player.Listener#onRenderedFirstFrame())、[音频焦点规则](https://developer.android.com/media/optimize/audio-focus) 与 [SurfaceProducer 生命周期](https://api.flutter.dev/javadoc/io/flutter/view/TextureRegistry.SurfaceProducer.html)。Surface 在尺寸/格式或生命周期变化时可能更换，本实现重新取值核验，避免把旧 Surface 证据继续当作有效接管。

## 实际运行证据

Pixel 6 / Android API 35 / ARM64 模拟器，软件 GPU `swiftshader_indirect`。自动集成运行使用 Debug；样本仍为本地 faststart/尾部 moov 两个 8 秒 H.264/AAC MP4，每个 726,833 字节。loopback 18771 经 adb reverse 访问。资源命名空间每轮独立，不是业务 CDN、跨进程恢复或物理手机验收。

| 检查 | 最终结果 |
| --- | --- |
| standby 暂停准备 | B 为 playerId=2 / textureId=1，Surface 代次=2 / 输出 epoch=3；位置保持 2000ms、playWhenReady=false、volume=0 |
| 同 player/Surface 复用 | 提交仍使用上述身份与输出，目标 metadata PTS=2000ms；renderer 首帧独立记录且不带 PTS；挂载确认匹配相同代次 |
| 接管后持续推进 | 原生位置 3149ms；后续新 metadata PTS=3208.333ms，native 时点晚于挂载；没有只停留在预载时的首张图 |
| 没有挂载确认 | 故意只保留 A 的裸 VideoPlayer，B 两秒后 `output_not_attached` 回滚；恢复 A，仅保留一个 player |
| 暂停待接管事务 | 先确认 native pendingPlayerId 存在再暂停；事务回滚，player 不播放且静音，无声音租约 |
| 快速选择 | B 被 C 撤销且未激活，C 正确提交；入槽/退槽历史不超过两个 player |
| 原生拒绝 | 错资源、错目标、旧代次、第三 player、错误 Surface 挂载和错误控制版本均拒绝；待机普通 play/volume 调用不能取得声音 |
| 数据降级 | 禁用 L3 不保留 standby；选择时重新准备单 player，标记 `cold` / `data_only_reprepare`；已暂停的选择供帧后仍暂停 |
| 准备失效 | 改变 standby 原生位置后 preparedReady=false；选中该条会销毁旧槽并冷准备新 player，不计 L3 命中 |
| 实际焦点丢失 | 另建官方后端的原生播放器请求焦点，触发 Feed 的 Android 焦点丢失回调；controlRevision 增加，暂停静音并释放；另一播放器停止后也不自行恢复，显式播放才重新取得焦点 |
| 完成与下一条 | A 播放完成后释放焦点；B 仍可复用预载输出并按原用户意图播放 |
| 授权到期 | 三秒到期的选中源停止已缓冲内容，撤销声音及焦点；客户端再次选择该过期源被拒绝 |
| 竖屏页面 | 实际进入、下一条暂停解码准备、提交 L3、暂停、复制记录和返回均通过；先释放再恢复单播，窗口保持竖向 |

[原始报告](playback-engine-batch10-android-native-feed.json) 与 [独立摘要](playback-engine-batch10-android-native-feed-summary.json) 复核 21 份 native 状态快照。观察到 22 次原生 take 尝试、19 次提交；其中 6 次 L3 尝试、3 次提交，另 3 次为故意缺挂载、暂停撤销、错误 Surface 的对照。这些是受控反例场景的分母，不是业务覆盖率/成功率或性能基线。

独立工具核验同 player/texture/Surface/epoch、入槽释放预算、目标与证据等级、先停 A 后确认 B 的顺序、焦点所有权、控制版本、缺失回滚/失败及竖屏检查；拒绝丢弃 native 事件。Dart/native 事件各上限 128，报告不输出 URL、headers 或能力令牌。

`video_frame_about_to_render` 是 metadata；`rendered_first_frame` 独立且没有 PTS；`flutter_texture_attachment_ack` 是应用在 Flutter frame 后声明绑定完成。该声明不是 GPU 消费、系统最终显示或精确图像内容确认。native playWhenReady/volume/focus 只验证控制状态和授权顺序，没有做真机声学双声、音频排空或音画同步测量。等待、测试 pump 与预测窗口影响时点，本批不计算 first-visible 延迟或提速比例。

## 回归与修复

最终 `bash tool/check.sh` 通过：主库 **158**、Demo **79**，共 **237 项 Flutter 单元/组件回归**；格式、双包静态分析、**16 项真实 HTTP**、**52 项 Python**、原有 Swift 帧/区间/保留纹理契约检查均通过。新增 13 项 Dart 契约覆盖资源/原生回执、释放失败、初始化期间关闭、冷准备状态、renderer 禁止借 PTS、原生撤销推送、遗漏推送时旧权限拒绝和初始能力降级。

Android native lint 无 baseline 通过；JVM **22 项**通过（原帧探针 7、缓存策略 7、输出代次/Surface/目标与并发单次证据 8）。没有使用跳过依赖验证的构建参数；既有 Gradle/AGP/Kotlin 升级提示保留。

实际 Android 集成 **21 项**：本批 Feed 13 项，上一批共享缓存 6 项，默认后端共存/旧三路线 2 项。旧 direct/rangeProxy/legacyProxy 的位置和目标 PTS 各 **30/30**，没有路线静默回退。共享缓存的两种 MP4 完整复用、零新增回源、增量供数、权限/版本/错误响应与取消隔离重新通过。见 [缓存回归](playback-engine-batch10-android-cache-regression.json)、[缓存摘要](playback-engine-batch10-android-cache-regression-summary.json)、[三路线回归](playback-engine-batch10-android-frame-regression.json)、[三路线摘要](playback-engine-batch10-android-frame-regression-summary.json)。本批没有重新运行 iOS UI，iOS 原生实现未改。

初次页面检查发现冷准备的当前槽会短暂显示“下一条已解码准备”，使等待该标签的操作提前选中下一条；真实接管按冷路径记录，并未伪报 L3。现在标签限定为未显示的 `l3_renderer_surface` standby，新增用例核验。强化 controlRevision 后，直接原生测试也补上必需的版本参数并另测旧版本拒绝。保留 [早期验证失败与修复记录](playback-engine-batch10-android-feed-initial-validation-failures.json)。

## 产物与复现

生成实验开启的 ARM64 Debug 和 Profile 包，以及默认关闭的 ARM64 Profile 包，均按 ABI 分包。三个包只含 arm64-v8a，开发 debug keystore 签名；versionName=0.1.1，源码 buildNumber=2，经 ABI 编码为 versionCode=2002。最低 SDK=24、target SDK=36；只在 API 35 模拟器验证运行。

开启 Profile 的 AOT 引用 Feed、共享缓存、帧通道，默认 Profile 不引用；这只说明 Dart 实验入口裁剪，不代表 APK 内所有可选原生类消失。包未安装物理手机，开发签名也不是发布签名。[产物与 SHA256](playback-engine-batch10-android-native-feed-artifacts.json) 同时记录实现/验证源和原始报告指纹。

开启 Profile 包另在有窗口的 API 35 模拟器复核：页面完成下一条解码准备，点击下一条后显示“已复用预载播放器与 Surface”，暂停后保留画面；窗口为 1080×2400、rotation=0。见 [竖屏预览](../example/build/demo/brighton-android-native-feed-portrait-preview.png) 与 [核对记录](playback-engine-batch10-android-feed-preview.json)。此前一次会话曾出现数据预载降级，未捕获触发原因；重新进入页面的新会话完成 L3 接管。该预览仅核对布局和应用状态，不增加 GPU/系统目标画面、真机声音或性能验收结论。

仓库根目录：

```bash
bash tool/create_playback_fixtures.sh
python3 tool/serve_playback_fixtures.py --directory example/build/fixtures --manifest example/build/fixtures/android-feed-defines.json --port 18771 --native-cache-checks
adb reverse tcp:18771 tcp:18771
```

在 example 运行：

```bash
flutter test integration_test/android_native_feed_test.dart -d <android-device-id> --dart-define-from-file=build/fixtures/android-feed-defines.json --dart-define=ANDROID_NATIVE_FEED=true --reporter expanded
flutter run --dart-define-from-file=build/fixtures/android-feed-defines.json --dart-define=ANDROID_NATIVE_FEED=true --dart-define=NATIVE_SHARED_CACHE=true
flutter build apk --profile --split-per-abi --target-platform android-arm64 --dart-define-from-file=build/fixtures/android-feed-defines.json --dart-define=ANDROID_NATIVE_FEED=true --dart-define=NATIVE_SHARED_CACHE=true
```

默认包省略两个实验 define。页面入口“原生 Feed 预载”，日志报告前缀为 `BRIGHTON_ANDROID_FEED_JSON=`，也可复制接管记录。测试退出会卸载测试包，需保留主机日志。仓库根目录可复核：

```bash
python3 tool/summarize_android_feed_report.py docs/playback-engine-batch10-android-native-feed.json
bash tool/check.sh
# example/android
./gradlew :brighton_native_android:lintDebug :brighton_native_android:testDebugUnitTest --tests 'dev.brighton.videoplayer.Brighton*Test'
```

## 后续门禁

至少 12 条真实业务 MP4、业务 A/B 页、双端物理设备、不同 codec/分辨率与 API 24 等更低系统、GPU/系统可见目标内容、声学重叠/排空和音画同步仍待验收。多 engine/音频插件、实际 decoder/样本/GPU 内存、动态低功耗/热压及网络优先级、长时快速反向滑动、真实后台/中断和缓存损坏/恢复/自动回退仍需专项验证。延迟、功耗、流量、发热与发布门禁未冻结；本批不以原型结果完成 T21/T22/T23 总勾选。
