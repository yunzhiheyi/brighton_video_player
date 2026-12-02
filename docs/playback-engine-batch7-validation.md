# 第七轮：iOS 模拟器公网运行基线

日期：2026-11-28。使用第六轮已有 0.1.1+2 Debug Simulator App；本轮源码修复尚未编入此产物。iPhone 18 Pro / iOS 27.0 / ARM64。

## 环境与运行

在允许访问本机系统服务后，simctl 正常枚举已启动的模拟器。已有 Runner.app 安装成功、启动成功；单播观察到 Big Buck Bunny 播放画面，原生位置推进。之前的 CoreSimulator 连接失败不再是当前阻碍。该结果仅是有限样本的模拟器播放观察，未做可见首帧计时或双端真机性能验收。

## 三路线结果

每轮计划 11 条公开功能样本 × 5 项，共 55 项。超时门槛维持原有 12 秒，未为取得通过结果而放宽。

| 所选路线 | 通过 | 超时 | 未执行 | 实际路线与结果 |
| --- | --- | --- | --- | --- |
| Direct | 5 | 1 | 49 | 首条打开/重播/Seek25/Seek75/重进通过；第二条打开超时 |
| Range proxy | 0 | 1 | 54 | 首条 ready 时已回源到 direct，未在门槛内观测到足够位置推进 |
| Legacy proxy | 5 | 1 | 49 | 首条 5 项在 proxy 下通过；第二条回源 direct 后打开检查超时 |

原始报告：[Direct](playback-engine-batch7-ios-direct.json)、[Range](playback-engine-batch7-ios-range.json)、[Legacy](playback-engine-batch7-ios-legacy.json)。所有整轮均未通过，取消后的 notRun 保留在计划中。ready 数和 readyRate 不能替代自测通过率；选择 Range 而实际回源 direct 也不能计为 Range 验收。

日志包含原生请求取消和超时；未据此断言根因是 CDN、ATS 或播放器。下一轮使用本地可控媒体隔离公网耗时，再决定需要修改的链路。

## 报告复核

新增 `python3 tool/summarize_playback_report.py <report.json> ...`，只复核各输入的 current 轮；不自动合并 previousRuns，避免重复统计历史。验证计划、逐项身份、计数、原生查询、实际路线及释放状态。退出 0 表示输入报告的所选路线检查全部通过，1 表示有效报告但未通过，2 表示无效或无法读取。不会把结果提升为真机、准确目标画面或性能验收。5 项报告回归验证通过、回退、超时分母、释放失败、注入后端及无效记录。

T12/T13/T15/T16/T19/F07/I09 保持未勾选。模拟器安装启动这一步完成，双端真机及业务资源验收仍未完成。
