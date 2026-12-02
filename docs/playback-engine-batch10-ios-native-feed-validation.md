# 第十轮 iOS 子批次：原生 Feed 与 L3 接管原型

日期：2026-11-29。本批从单播放器 preroll 推进到 iOS 原生双槽 Feed：复用已经准备的 player/item/纹理，加入原生声音租约、输出消费门控、回滚和数据预载降级。启动、竖向滑动、返回都保持竖屏。默认官方后端和原有 Dart Feed 不切换；Android 本批未改原生实现。

这是 T22/T23 的 iOS 原型子项，未完成 T21/T22/T23 双端总验收。尤其没有把 preroll、纹理回调或 native mute/rate 当作系统可见画面、物理音频或低延迟性能验收。

## 实现与边界

- `IOS_NATIVE_FEED=true` 独立启用；进入“原生 Feed 预载”前等待现有播放器关闭，返回前等待 Feed 所有播放器和源租约释放。失败阻止创建替代单播。
- 原生 Feed 独占一个 engine 内的可选后端，最多两个 player，含待创建预算：当前和预测下一条。只支持授权、强 ETag、已知长度的原 MP4/default tracks，使用上一批 ResourceLoader 与进程内共享缓存；未增加磁盘缓存。
- 下一条初始化、暂停 Seek、1× preroll 后，还需真实 AVPlayerItemVideoOutput 目标像素缓冲区，才能标记 `l3_decoded_texture`。它保持静音、rate=0、目标位置不推进；不依赖在 Flutter 中挂一个隐藏播放器来解码。
- 提交前核对 ResourceKey/权限/版本/码流、强 ETag、长度、目标和 native item/准备有效性。相同资源的新签名地址可匹配，原租约授权仍需有效。被 Seek 改变的槽不能仅凭 Dart ready 标记接管。
- L3 路径保留同一 player/item/texture，原生先暂停/静音 A，再等待 B 的纹理回调返回所保留的目标缓冲区，之后才激活 App 音频会话并按最新意图授予 B。Dart 随后关闭 A，再准备下一条。
- 两秒内没有消费匹配输出，或准备/授权/音频激活失效，回滚到仍有效的 A；恢复声音还需用户当前希望播放。操作代次单调，暂停/换片/后台/关闭撤销待接管，旧完成不能恢复声音。普通 plugin play/volume 调用不能使待机槽取得播放/声音权限。
- 显式关闭 L3、内存或热状态通知会停用本次 Feed 的深预载，卸下待机 item。数据预载只持有有界缓存窗；提交时先释放旧 player，再创建一个当前 player，执行必要的初始化/Seek，并静音解码目标新帧后交接。此冷路径不依赖 standby/preroll，不标作 L3，也不保证有界字节窗已覆盖全部最小解码依赖。
- 后台/中断/耳机路由丢失暂停静音，返回前台保持暂停；用户显式播放才能继续。多 engine/其他音频插件的协同仍待验收，演示路由按独占播放音频处理。
- 页面采用 120ms 稳定方向预测，只有选中项挂载可见播放器；至多一个相邻预载槽。没有借此宣称完整的低电量、带宽、硬件 decoder 数量或热压调度已实现。

原生与 Dart 的接口、持有关系、供帧等级和限制见 [Feed 契约](../packages/brighton_native_avfoundation/FEED_HANDOFF.md)，实现入口为 [Feed adapter](../packages/brighton_native_avfoundation/lib/feed_session.dart) 和 [原生 coordinator](../packages/brighton_native_avfoundation/darwin/brighton_native_avfoundation/Sources/brighton_native_avfoundation/BrightonFeedCoordinator.swift)。Apple 说明 AVFoundation 可自动激活 App 音频会话，因此 muted 本身不证明真机 focus 行为；显式激活可检查失败，见 [官方音频会话指南](https://developer.apple.com/library/archive/documentation/Audio/Conceptual/AudioSessionProgrammingGuide/ConfiguringanAudioSession/ConfiguringanAudioSession.html)。

## 实际运行证据

iPhone 18 Pro / iOS 27.0 / ARM64 Simulator，Flutter 3.47.5、Dart 3.13.4、Xcode 27.2。仍使用本地 faststart/尾部 moov 两个 8 秒 H.264/AAC MP4，每个 726,833 字节，loopback 18769。不是业务 CDN、进程重启或双端真机验收。

| 检查 | 最终结果 |
| --- | --- |
| 已解码 standby 保留 | B 为 playerId=2 / textureId=1，暂停静音于 2000ms；等待后原生位置仍为 2000ms |
| L3 复用 | 提交仍是同一 playerId=2 / textureId=1；目标缓冲区 PTS=2000ms，原生 item 身份复核；没有在提交路径重建播放器 |
| 持续播放 | 接管后原生位置 2971ms，随后另行观察到新纹理帧 PTS=3000ms；不是只展示准备时保留的一张图 |
| 输出门控与回滚 | 故意只挂载 A、不消费 B 纹理；两秒后 `output_not_consumed`，恢复 A 的控制状态，只剩一个 player |
| 待接管时暂停 | 确认 native pendingPlayerId 存在后提交暂停；事务 `new_intent` 回滚，所有保留 player rate=0 且 muted，无声音租约 |
| 快速换片 | B 被较新的 C 撤销，B 未激活；C 正确准备/提交，原生入槽/退槽历史不超过两个 player |
| 原生拒绝 | 错资源摘要、错目标、旧代次拒绝；第三个 player 创建失败；普通待机 play/volume 调用不能获得声音 |
| 数据预载降级 | 禁用 L3 时不创建 standby；选择 B 重新准备，冷输出和 `data_only_reprepare` 单独标记 |
| 预算下降后的暂停切换 | 已解码 standby 被撤销；单播放器冷准备 B，供帧后仍暂停静音，不恢复旧播放意图 |
| 准备失效 | 直接改变 standby 原生位置，native preparedReady=false；选择同条时销毁旧槽并冷准备新的 player，不伪报 L3 命中 |
| 失败与后台 | 错误 ETag 的 warm 未取得声音；后台取消、返回前台仍暂停；关闭后重新打开，native slots 为空 |
| 竖屏页面 | 实际进入、预载、下一条复用、暂停与返回通过；先释放，再恢复单播，窗口保持竖向 |

[Feed 原始报告](playback-engine-batch10-ios-native-feed.json) 保留原生入槽/退槽、暂停、目标准备、纹理消费和提交时点。Dart/native 事件各上限 128，独立复核拒绝丢弃历史、第三槽、双声音租约、错目标/资源/代次、伪造 L3、先授音再供帧、缺失失败/回滚与竖屏检查。见 [独立复核摘要](playback-engine-batch10-ios-native-feed-summary.json)。本次复核 13 份 native 状态快照，最多观察到两个 player；硬件 codec 数量未测。

`prepared_texture_buffer_provided` 只表示复用的解码缓冲区被纹理回调提供；冷准备使用 `cold_texture_buffer_provided`。接管后新帧仍使用已有 `texture_buffer_provided`，分开记录。上述都不是 OS 最终显示或内容图像比对。原生 `rate=0/isMuted` 与单声音租约只核对控制状态及操作顺序，没有测硬件音频排空、双声声学信号或音画同步。准备等待、测试 pump 与用户稳定窗口会影响记录间隔；不将它们换算成 first-visible latency 或提速比例。

## 回归与修复

最终 `bash tool/check.sh` 通过：主库 **158** 项、Demo **66** 项，共 **224 项 Flutter 单元/组件回归**；格式、双包静态分析、**16 项真实 HTTP**、**44 项 Python**、原 Swift 帧探针、**8 组区间/preroll 契约**和新增 **5 组保留纹理契约**通过。

实际 iOS 集成：本批 Feed **10 项**，上一批区间/preroll **8 项**，默认后端共存/旧三路线 **2 项**，共 **20 项**通过。旧 direct/rangeProxy/legacyProxy 三路线原生位置/新纹理分别 30/30；路由没有静默回退。上一批冷缓存增量供数、两种布局完整缓存复用、共享取消、四项目标帧与 preroll 也已重新通过。原始数据及复核见 [区间回归](playback-engine-batch10-ios-range-regression.json)、[区间摘要](playback-engine-batch10-ios-range-regression-summary.json)、[三路线回归](playback-engine-batch10-ios-frame-regression.json)、[三路线摘要](playback-engine-batch10-ios-frame-regression-summary.json)。

初次旧路线回归捕获了一个释放后的未处理 RangeRequestCancelled，保留 [失败记录](playback-engine-batch10-ios-cancellation-failure.json)。显式 ProgressiveRead.cancel 现在在 async-generator 内收束自己的取消，不等已取消的下游订阅来接错误；finally 先标记断开再撤销读取。其他 owner 的 loader 取消仍向消费者报错，未吞掉真实读取失败。两个新用例分别核对这两个边界，修复后的旧三路线已通过。此前失败没有被当作通过。

新增 8 项 Dart 适配契约还核对资源匹配、原生伪造准备/目标拒绝、释放失败阻止换片、初始化期间关闭、有界统计和报告脱敏。报告工具另有 8 项反例检查，拒绝把重新创建的 player 或 preroll-only 凭据标为 L3。

## 产物与复现

生成启用 Feed/区间实验的 iOS Simulator Debug 竖屏包，以及实验开启/默认关闭的两份 iOS ARM64 Profile 未签名包。设备包只验证编译、架构、最低版本与开关裁剪，未签名安装到物理手机。[产物与 SHA256 清单](playback-engine-batch10-ios-native-feed-artifacts.json) 同时记录实现源、验证源及报告指纹。

仓库根目录启动服务：

```bash
bash tool/create_playback_fixtures.sh
python3 tool/serve_playback_fixtures.py --directory example/build/fixtures --manifest example/build/fixtures/ios-feed-defines.json --port 18769 --native-cache-checks
```

在 example 运行：

```bash
flutter test integration_test/ios_native_feed_test.dart -d <ios-simulator-id> --dart-define-from-file=build/fixtures/ios-feed-defines.json --dart-define=IOS_NATIVE_FEED=true --reporter expanded
flutter run --dart-define-from-file=build/fixtures/ios-feed-defines.json --dart-define=IOS_NATIVE_FEED=true --dart-define=IOS_RANGE_PREROLL=true
# 未签名设备编译检查；默认关闭实验时省略最后两个 define
flutter build ios --profile --no-codesign --dart-define-from-file=build/fixtures/ios-feed-defines.json --dart-define=IOS_NATIVE_FEED=true --dart-define=IOS_RANGE_PREROLL=true
```

入口“原生 Feed 预载”，记录通过 `BRIGHTON_IOS_FEED_JSON=` 或页面“复制接管记录”导出。当前服务只监听 loopback，物理手机不能直接使用该模拟器地址。仓库根目录可运行：

```bash
python3 tool/summarize_ios_feed_report.py docs/playback-engine-batch10-ios-native-feed.json
bash tool/check_prepared_texture.sh
bash tool/check.sh
```

## 下一步

Android 仍需对应的 standby player/Surface 与原生音频事务；iOS 原型需补多 engine 协同、硬件 decoder/内存和热压、低电量/带宽优先级、长时反向滑动及真实中断/耳机/后台设备验收。至少 12 条真实业务素材、业务 A/B 页、双端物理设备、精确可见目标画面和硬件音频/同步，以及延迟、流量、功耗/发热门禁仍未完成。T21/T22/T23 保持部分实现状态；本轮没有借助模拟器原型完成总勾选。
