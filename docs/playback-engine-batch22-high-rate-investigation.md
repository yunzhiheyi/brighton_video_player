# 第二十二批：单播放器高码率素材复现与撤回

2026-11-29。按“有可复现问题和可验证收益才保留，收益不成立就撤回”执行。本轮没有保留新的生产播放策略，普通入口仍为上一批构建 2011，Housebell 保持竖屏上下滑动。首次进页的合理 loading 继续接受。

## 复现与候选策略

针对上一批反复失败的第 9 条 Housebell 素材，使用单播放器、关闭 L3 邻居预载、新缓存身份测试，原始 URL 不加测试参数。已校验缓存片段的 MP4 元数据显示：9,535,538 字节、约 2.204 秒、1440×1440 HEVC，整个文件平均约 34.6Mbps。固定 1MiB 网络窗口只相当于约 0.24 秒的平均媒体字节，可能受到连续 HTTP 响应头等待影响。这是待验证的原因，不能据此认定所有停顿均由窗口引起。[素材布局](playback-engine-batch22-source8-layout.json)

尝试在取得真实片长后，按一秒平均文件字节配置网络读取窗口，64KiB 对齐、最小 1MiB、最大 4MiB；短范围读取仍保留原来的有界余量，预取、两路网络并发、三槽上限、缓存和超时均不变。该方案会将两路传输的逻辑缓冲上限从约 2MiB 提高到约 8MiB，不属于免费的优化。

## 验证结果与撤回依据

受控媒体为本地生成的 2.2 秒 H.264/AAC 高码率测试片，不是对 Housebell 重新编码。服务器为每次响应固定增加 500ms 的响应头等待。两组均用新缓存身份和真实 AVPlayer，没有邻居播放任务。

| 检查 | 固定 1MiB | 候选按码率窗口 |
| --- | --- | --- |
| 受控播放 HTTP 请求数 | 12 | 5 |
| 受控选择到就绪 | 4711ms | 2449ms |
| 受控播放时钟最长无推进观察 | 261ms | 261ms |
| 真实 Housebell 第一次检查 | 中途目标新帧未到，失败 | 8249ms 就绪，中途目标新帧到达 |
| 候选真实 Housebell 再次检查 | 未重复建立此列基线 | 11333ms 就绪，中途目标新帧仍未到，失败 |

受控请求数和就绪等待确有下降，但收益主要发生在进入播放前；受控播放连续性没有改善。真实素材在候选策略下仍能复现“原生时钟推进到约 2.15 秒，却没有收到 1 秒目标附近的真实纹理帧”，不能用时钟当成视频正常播放。两次公网测试结果也不能作为稳定延迟改善的证据。因此撤回候选策略的全部七个文件，恢复生产 1MiB 窗口，没有放宽断言、重试次数或超时。

[受控基线](playback-engine-batch22-high-before.json)、[受控候选](playback-engine-batch22-high-verified.json)、[真实素材基线失败](playback-engine-batch22-real-before.json)、[候选首次通过](playback-engine-batch22-real-after.json)、[候选复测失败](playback-engine-batch22-real-repeat-failure.json)。另保留[测试配置错误记录](playback-engine-batch22-high-window-expectation-failure.json)：第一次将本地片的预期窗口错填为 4MiB，实际按片长计算为 3,866,624 字节；修正测试参数后重跑，未改生产公式。

## 保留的工作

- 单播放器回归测试：除时钟推进，还要求 1 秒及 2 秒目标附近的新纹理帧，避免把音频/时钟推进误当作持续视频输出。还原策略后本地测试通过，两处目标帧均到达。[还原后报告](playback-engine-batch22-restored-regression.json)
- 可重建的本地高码率测试片脚本，以及仅测试服务器启用的 `window_headers` 模式。没有新增用户功能或运行时配置。
- 原始成功、失败及撤回证据；不将一次公网成功替代反复测试的失败分母。

复现本地检查：

```bash
bash tool/create_high_rate_fixture.sh
python3 tool/serve_playback_fixtures.py \
  --directory example/build/fixtures/high-rate --port 18794 \
  --manifest /tmp/brighton-high-rate.json --native-cache-checks
# 另一终端，替换为本机 iOS 模拟器 ID：
cd example
flutter test integration_test/ios_high_rate_supply_test.dart \
  --no-uninstall -d <simulator-id> \
  --dart-define-from-file=/tmp/brighton-high-rate.json
```

`REAL_HIGH_RATE_SOURCE=true` 可对单条原始公网配置执行同一检查；不会改写其 URL。测试输出是纹理供给回执，不是真机屏幕或声学验收。

## 停止范围与剩余任务

生产源码与 [2011 清单](playback-engine-batch21-artifacts.json) 中全部 102 个源文件的 SHA-256 一致；模拟器恢复了该清单校验过的普通入口包，没有发布新构建。还原后执行全套检查与新增集成测试，详情见 [本轮清单](playback-engine-batch22-artifacts.json)。

真实第 9 条未缓存媒体的持续供帧故障仍未解决，全场景毫秒起播不成立。本轮停止继续改参数。下一步若继续处理，应先在实际网络下关联媒体帧缺口和 Range 到达时间，或比较宿主提供的适合短视频播放的媒体版本；不能从平均码率直接推出播放器预算。

其他未完成项仍是宿主 Flutter 业务接口/多路由接入、双端真机弱网与长时画面/音频/资源验收，以及按业务需要开展 HLS 和发布验证。组件已有刷新、分页、尾页再次查询和 Flutter 信息层接口；Housebell 演示仍使用本地 15 条元数据分组，未宣称对接其服务端分页。不新增这些范围之外的功能，也不勾选原任务的总验收。
