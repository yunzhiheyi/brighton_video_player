# 第二十三批：第 9 条时钟与视频帧错位的定位

2026-11-29。本轮先定位，不以最终偶尔能出画面作为修复成功。已定位到视频供数迟到时，Feed 播放时钟仍推进，且现有恢复分支没有覆盖这种状态。尝试恢复系统自动等待后，受控同步改善，但公网起播等待未通过，因此撤回候选，生产代码保持 2011。

## 同一原片的对照

从原始地址完整取得第 9 条，校验强 ETag 和 9,535,538 字节长度，SHA-256 为 `6d1c1728ef76f16e03caa4b603ee1a0a4ddc3c245544fee22f5b6740a32191fb`。FFprobe 确认约 2.204 秒、1440×1440 HEVC、66 个视频样本；不是上一批稀疏缓存重建的媒体。[完整原片验证](playback-engine-batch23-source8-verified.json)

媒体布局很不均匀：103 个 AAC 样本全部结束于偏移 4,177,412；1.004 秒视频关键帧从同一偏移开始，占 353,547 字节，后续视频仍延伸至约 9.5MB。音频已到齐不能代表后半段视频已可用。

测试只使用一个播放器，关闭邻居 L3 预载，每次使用新缓存身份，页面保持竖屏。纹理证据只记录新 CVPixelBuffer 的 PTS，重复返回旧画面不计入新帧。

- 本地完整供数：同一原片持续取得约 38、271、471、771、971、1204、1404、1638、1838、2071ms 的新纹理帧，播放约 2.45 秒。该条件下没有持续的解码失败或纹理完全不刷新的现象。[本地原片观察](playback-engine-batch23-diagnose-local-before.json)
- 500ms 响应延迟：出现供数不足和视频帧跳跃，但最后能提供画面；仅凭“最终到片尾”容易误判成功。[轻延迟观察](playback-engine-batch23-diagnose-delayed-before.json)
- 1200ms 响应延迟：保持原始字节及正确 Range/ETag，复现时钟先结束、画面数秒后才到。最后用严格检查再次复现：时钟 2494ms 时已到片尾，近片尾新帧 7562ms 才观测到，迟到 **5068ms**。[还原后的严格失败](playback-engine-batch23-diagnose-starved-restored-strict.json)
- 原始公网供数：采样约 2519ms 时钟已到片尾，近片尾新帧约 10310ms 才到；迟到约 **7.8 秒**。中间只观测到约 738ms 的视频，随后跳到约 2171ms。[公网原策略观察](playback-engine-batch23-diagnose-public-before.json)

前几份观察报告的 `passed=true` 只代表旧诊断条件“时钟最终结束且最终有后段帧”，不代表没有错位。新增严格检查要求近片尾视频不能在时钟结束后再迟到数秒；保留原始观察报告，没有改写其历史字段。

初期复用上一批测试时，另有一次本地检查取得中途及片尾帧后，在读取可选统计时因空值失败；它未被归类为解码失败。该 [本地初查](playback-engine-batch23-preliminary-local-before.json) 与 [延迟初查](playback-engine-batch23-preliminary-delayed-before.json) 也保留，后续以新的关联诊断和严格复测作为本轮依据。

## 已定位的代码缺口

`BrightonFeedCoordinator.enroll` 为整个 Feed 关闭 `automaticallyWaitsToMinimizeStalling`；获准播放后，`VideoPlayer.updateRate` 将速率设为 1。断粮快照中，视频前向缓冲已是 0，原生仍为 `rate=1`、播放状态，时钟继续走完。

现有 `recoverBuffer` 只在 `p.player.rate == 0` 时恢复播放，并由 `loadedTimeRanges` 更新触发。它没有在活动视频缺数时主动停表，也不会处理“rate 仍为 1，但视频已落后”的状态。因此此次故障不是仅仅首条初始化慢：它发生在已经接管播放之后；即使后续字节最终补齐，也可能只剩片尾画面，先前的视频时刻已经被时钟越过。

这些证据将问题收窄到供数不足与播放时钟控制之间的缺口；不等于已排除所有模拟器、解码或网络问题，也不代表所有 Housebell 素材都有相同布局。

## 候选、收益与撤回

只尝试一项生产候选：活动播放器获准播放后恢复系统自动等待，暂停及预载准备阶段仍保持原来的显式控制。依据是 [Apple 自动等待说明](https://developer.apple.com/documentation/avfoundation/avplayer/automaticallywaitstominimizestalling)：系统可在预计会断粮时等待；不能假设打开这一开关就符合短视频切换要求。

| 检查 | 原策略 | 候选自动等待 |
| --- | --- | --- |
| 受控严格片尾迟到 | 5068ms | 216ms |
| 受控接管后观察时长 | 7575ms | 9406ms |
| 公网接管后 20 秒检查 | 时钟先结束，视频约 7.8 秒后追到 | 时钟停在 0，仍未进入正常播放，失败 |

候选控制了时钟错位，但没有加速供数，并增加了等待。公网候选最后仍在等待、约 2 秒已缓冲、缓存覆盖约 8.88MB；这只是 20 秒窗口内未起播，不能宣称永久死锁。没有延长断言期限来凑通过，完整保留 [受控候选](playback-engine-batch23-diagnose-starved-auto-wait.json) 和 [公网候选失败](playback-engine-batch23-diagnose-public-auto-wait.json)。

因此已撤回自动等待候选；上一批撤回的 1–4MiB 扩窗也没有重新引入。没有增加重试、连接数、播放器数，或改动冷启动/首帧/声音授权门槛。

## 保留与复现

保留 `ios_frame_supply_diagnosis_test.dart`：关联时钟、缓冲范围、缓存覆盖和新视频帧，严格检查近片尾帧迟到不超过 500ms 的观察余量。该余量覆盖测试泵帧/轮询抖动，不是产品性能目标；当前原策略在受控断粮下明确失败。服务器新增的 `frame_headers` 模式仅在测试开关下启用。

使用单条 `VIDEO_SAMPLES` 配置可对原公网素材执行检查。要复现受控故障，将同一经校验原片放入本地目录：

```bash
python3 tool/serve_playback_fixtures.py \
  --directory <original-clip-directory> --port 18795 \
  --manifest /tmp/brighton-frame-source.json --native-cache-checks
# 在生成的单条样本 URL 后加 ?mode=frame_headers；另一终端执行：
cd example
flutter test integration_test/ios_frame_supply_diagnosis_test.dart \
  --no-uninstall -d <simulator-id> \
  --dart-define-from-file=/tmp/brighton-frame-source.json
```

当前代码在此受控断粮检查下预期失败，不应删断言使其变绿。本轮还原后的普通自动检查、本地完整供数严格回归、102 个生产源码校验值及恢复的普通竖屏演示见 [验证清单](playback-engine-batch23-artifacts.json)。本轮没有修复结论，也没有新演示构建号。

后续修复需要把活动视频的缺数、停表、恢复和 Flutter 缓冲提示作为同一状态验证，并覆盖暂停、快滑抢占、返回与退出。已有证据不足以直接采用全局自动等待；本轮不继续追加未经验证的缓冲状态机。公网正常播放、毫秒级切换及双端真机总门禁保持未完成。
