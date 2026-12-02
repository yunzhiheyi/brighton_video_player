# 第二十五批：连续快滑、弱网与中断重试恢复

2026-11-30。本批只保留一处生产修改：修复超时重试被暂停打断后，恢复播放仍停在旧失败实例的问题。未更改 iOS 停表水位、8 秒上限、供数窗口、网络并发、缓存或预载预算。普通 Housebell 竖屏上下滑动演示构建号 2013。

## 可复现问题与同测对照

复现步骤：第 9 条原片断粮超时 → 点击重试 → 新播放器弱网初始化期间暂停 → 再恢复播放。测试为重试使用新缓存身份和固定 3 秒响应头等待，使取消窗口可重复；原片字节与校验不变，业务项 ID 始终相同。

旧逻辑只比较当前业务项 ID 与活动项 ID。重试开始时界面错误已清除，暂停又撤销了新初始化，旧失败实例却仍保留相同活动项 ID。再次播放因此跳过重新选择，原生失败实例的保护正确拒绝播放，结果是恢复后等待 10 秒、进度仍为 0。

修复后，显式恢复播放会同时检查当前项的终止错误：当前项已失败就重新选择，创建新实例；健康的同 ID 项直接恢复，其他项的旧错误不触发重建。继续沿用已有取消代次、释放屏障和有限供数恢复，不新增后台自动重试。

| 相同复现与断言 | 原代码 | 候选修复 |
| --- | --- | --- |
| 暂停打断重试后恢复 | 10 秒观察期进度 0，失败 | 新实例 3 接管，持续进度至少 500ms，并提供关联的新纹理帧 |
| 正常同 ID 恢复 | 不重建 | 保持不重建 |
| 其他项的旧错误 | 不触发当前项重试 | 保持不触发 |

先以单元测试复现，再用实际 iOS 播放器复现；之后临时恢复原代码、使用相同最终测试重新执行，仍失败。重新应用候选后同测通过，普通超时重试也通过。因此保留该修改。[同测原代码失败](playback-engine-batch25-retry-pause-before-same-test.json)、[同测修复通过](playback-engine-batch25-retry-pause-after-same-test.json)、[普通重试](playback-engine-batch25-retry-normal.json)。

## 连续快滑叠加弱网

用同一份经校验的第 9 条完整原片，构造 15 个不同逻辑项和 URL 标签，每次 HTTP 响应固定延迟 1200ms。每组连续 20 次上下滑动，方向为上滑 10 次、下滑 6 次、再上滑 4 次，不在手势间等待预载就绪。这是一个高码率原片的受控弱网检查，不是 15 条不同公网视频或真实蜂窝网络验收。

| 手势间隔目标 | 实际间隔范围 | 连续手势 | 最后停滑到就绪 |
| --- | --- | --- | --- |
| 100ms | 110–117ms | 20/20 | 3788ms |
| 200ms | 213–218ms | 20/20 | 326ms |
| 300ms | 306–323ms | 20/20 | 383ms |

60 次手势全部完成，三组最终均选中第 9 个逻辑项，取得持续时钟推进和关联的后续目标新纹理帧。快照验证最多三播放器、最多一项待处理工作、唯一声音归属，迟到任务未回跳，退出释放成功。[原始压力报告](playback-engine-batch25-weak-stress-verified.json)、[严格间隔及输出摘要](playback-engine-batch25-weak-stress-summary.json)

首组最终接管记录为排队 2ms、源建立 1229ms、准备 2509ms、交接 22ms。未发现新的旧任务排队阻塞，等待主要落在源建立与准备。后两组包含前序下载的缓存，不能当作三轮全冷性能提升。当前修复解决的是恢复后不播放，不能据此声称将弱网快滑等待降至毫秒。

## 其他回归与交付

- 三个单元对照验证当前项失败需要重开、健康项和旧项错误无需重开。
- 根包 208 项、示例 113 项、Python 88 项、真实 HTTP 16 项及既有 Swift 检查通过，Dart 分析无问题。[单元前后对照](playback-engine-batch25-unit-comparison.json)
- 原公网 Housebell 100/200/300ms 三组真实手势通过，停滑就绪观察 334 / 382 / 401ms。[公网快滑摘要](playback-engine-batch25-fast-public-summary.json)
- 真实 15 条顺序、尾页主动查询及 14 次倒序返回，29/29 取得持续进度与关联的新纹理帧。第 9 条顺序就绪 2353ms、返回 83ms，倒序中位 79.5ms；包含预载与持久缓存。[尾页与返回](playback-engine-batch25-tail.json)
- 业务信息按钮、刷新、分页、暂停进度拖动和退出释放通过。[组件回归](playback-engine-batch25-component.json)
- 全套检查、普通入口 2013 包、竖屏截图、源码与证据哈希见 [交付清单](playback-engine-batch25-artifacts.json)。

唯一生产变更是 `lib/src/feed/feed_controller.dart` 的恢复选择条件。原生停表、恢复、超时及失败实例保护完全沿用第二十四批，不为压力测试调水位或延长期限。

## 保留的失败与复现方式

[最初实际复现失败](playback-engine-batch25-retry-pause-before.json) 与 [第一次修复成功](playback-engine-batch25-retry-pause-verified.json) 均保留。一轮 UI 检查读到了待绘制的错误状态、但尚未绘制重试按钮；测试补一次 `pump` 后再读取界面，同测原代码仍为进度 0、修复通过，没有放宽播放断言。[该 UI 采样失败](playback-engine-batch25-retry-pause-ui-frame-failure.json)

压力配置首版用了重复 URL，被既有去重规则缩为一条，三组均在开始播放前被样本数量断言拒绝。改为不同 URL 标签后重跑，未改动产品去重。

复现中断重试：沿用第二十四批的单条原片 `frame_timeout` 配置，执行：

```bash
cd example
flutter test integration_test/ios_buffer_timeout_ui_test.dart \
  --no-uninstall -d <simulator-id> \
  --dart-define-from-file=<single-original-timeout-config.json> \
  --dart-define=PAUSE_DURING_RETRY=true
```

连续压力使用 `feed_weak_swipe_test.dart`，输入至少 12 个不同 URL 的样本配置；本轮采用 15 个不同 `tag`、同一 `mode=frame_headers` 的原片 URL。正常演示继续使用真实 15 条 Housebell 配置，不使用这些压力测试逻辑项。

本批在已验证的恢复缺口处收尾。受控弱网仍有约 3.8 秒的选中项等待，公网和真机弱网、长时资源/功耗、实际屏幕帧与硬件音频总验收继续未完成，不宣称所有连续快滑均无卡顿。
