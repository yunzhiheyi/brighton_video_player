# 第二十批：iOS 公网冷起播供数与连续播放

2026-11-29。普通入口构建号 2010，Housebell 原始素材、竖屏整页上下滑动保持。本批缩短了可控冷路径的元数据等待，修复了完整缓存发布后仍等待冗余网络请求的竞态；**公网整轮冷起播尚未证明整体变快**，性能总验收继续保持未完成。

## 实现与边界

- 选中零点冷源大于 1MiB 时，最多 256KiB 的对齐尾部探测与 AVPlayer 初始头部供数并行，提前取得尾部 moov。初始化不等待探测完成；初始化结束即取消余量，最新选择、暂停、释放也会撤销。小文件和预测项不额外增加该探测，未知/错误响应仍受原有校验约束。
- 非零偏移的短范围读取不再一律扩展成 1MiB：保留至少 256KiB、至多 1MiB 的供数余量，按完整 64KiB 片段发布，EOF 精确裁切；初始头部和开放式顺序读仍为最多 1MiB。最初尝试的 64KiB 下限导致真实素材后续供数不足，已撤回。
- 新的有效完整片段发布后，可直接满足同缓存身份的重叠等待者，取消其不再需要的重复请求。之前这些等待者仍会等待网络，甚至在缓存已存在时因重复响应校验失败而中断。再次检查当前授权，只用经过验证的缓存，不读取或放宽不合法响应。诊断 `publishedCacheWakeups` 记录实际唤醒次数，未出现时可视为零。
- 全新播放器第一次零点准备省去重复 seek；已准备、已消费、取消后重复准备及非零目标仍定位。只对首次准备使用这一优化，避免把已消费的旧像素当成新输出。
- 最多三个播放器、两个在途网络任务、完整 preroll、真实暂停目标帧和纹理消费、单一声音授权、有限重试、32MiB 内存与 256MiB 磁盘预算保持。

## 受控故障复现

| 场景 | 结果 |
| --- | --- |
| 非零小范围需求的网络窗口 | 先前为 1048576 字节，本批为 262144 字节；这是单次请求窗口上限的变化，不是所有素材总流量降低 75% 的承诺。[之前](playback-engine-batch20-probe-before.json)、[之后](playback-engine-batch20-probe-after.json) |
| 同一片段被两个任务重复请求，一方先发布有效缓存，另一方延迟 2 秒返回不合法类型 | 修复前约 2007ms 后失败；修复后约 0.4 秒由发布者的有效缓存满足读取，取得正确字节，不等错误响应。远处读取与后台连接让出仍为个位毫秒。[之前](playback-engine-batch20-cache-publish-before.json)、[之后](playback-engine-batch20-cache-publish-after.json) |
| 约 4.9MB、moov 在尾部的 MP4，每次响应头固定延迟 3 秒 | 冷起播就绪观察 7578ms；加入并行探测后 5057ms，最终代码回归为 3667ms；均有实际时钟推进和真实纹理消费。不同进程的首个解码实例成本仍会波动，不能把所有差值归因于单一改动。[之前](playback-engine-batch20-overlap-before.json)、[并行探测初版](playback-engine-batch20-overlap-after.json)、[最终回归](playback-engine-batch20-overlap-final.json) |
| 尾部探测一直未完成，但视频已经初始化；或用户选择更新 | 单元回归确认探测不阻塞正常提交、旧租约随最新选择释放；旧探测不授予显示或声音。真实快滑回归也覆盖多次取消在途初始化。 |

`tool/create_playback_fixtures.sh` 可同时生成普通 faststart/尾部 moov、视频轨道晚 100ms 的 shifted 样本，以及在 moov 前插入 4MiB free box 的 large-tail 样本。原音视频 sample offset 保持，子目录不会改变普通区间回归所需的两个样本。[large-tail 轨道检查](playback-engine-batch20-large-tail-fixture.json)

复现并行冷起播：分别对 `example/build/fixtures/large-tail` 启动 `tool/serve_playback_fixtures.py --native-cache-checks --manifest <配置路径>`，运行 `ios_tail_overlap_test.dart --dart-define-from-file=<配置路径>`。网络竞态由 `python3 tool/check_ios_range_priority.py` 直接用实际 Foundation URLSession 与区间存储复现。

## 真实 Housebell：保留冷等待与失败

每轮使用新的缓存身份，原始 URL、ETag 和长度保持；轮内正常预测与有限恢复产生的片段允许复用。公网时段和 CDN 状态未受控，不作为严格性能 A/B。

| 轮次 | 冷列表就绪观察 | 结果 |
| --- | --- | --- |
| 本批基线 | 首条 11173ms，顺序中位 5340ms，范围 2000–11173ms | 15 条顺序 + 14 次返回，29/29 持续进度与后续目标新帧通过。[基线](playback-engine-batch20-cold-baseline.json) |
| 最终代码、新缓存身份 | 首条 9220ms，顺序中位 6238ms，范围 2004–16422ms | 29/29 通过；第 5 条执行了一次原有选中项恢复，其耗时完整包含在 13390ms 中。返回中位 87.5ms、最慢 151ms。[最终冷轮](playback-engine-batch20-housebell-cold.json) |
| 同一身份、应用进程重启 | 首条 642ms，其余顺序 74–100ms | 29/29 再通过；返回中位 78ms、最慢 95ms。PID 21622 → 25604。[重启](playback-engine-batch20-housebell-restart.json) |

最终两轮共 58 次真实播放与新帧检查。每条先确认实际时钟推进至少 500ms，再等待关联目标的新纹理帧，并核对资源身份、最多三个播放器和唯一声音授权；这不是长时无卡顿或屏幕物理首帧验收。

失败记录单独保留：64KiB 余量初版为 8 通过、1 失败、20 未执行，在约 1.4 秒播放处缓冲耗尽，[记录](playback-engine-batch20-cold-first-failure.json)；256KiB 余量、尚未并行尾部时为 10 通过、1 失败、18 未执行，[记录](playback-engine-batch20-before-overlap.json)；并行尾部但尚未修复缓存唤醒时仍为 10 通过、1 失败、18 未执行，[记录](playback-engine-batch20-cold-tail-initial-failure.json)。后两次都在第 11 条遇到初始化响应类型校验失败，未通过忽略校验或放宽门限掩盖。

本轮公网顺序中位数高于基线，不能宣称整体冷等待已经下降。受控路径缩短与一次完整公网通过，不代表 CDN 长尾、所有冷项失败或恢复等待已被彻底消除。

## 快滑和原生回归

- 100/200/300ms 手势间隔，每组 6 次真实上下滑动；两轮 6/6 通过严格间隔、最终资源、后续目标帧、持续进度、最多三槽及过时响应隔离检查；不等待预载准备完成再开始手势。
- 新缓存身份停滑到就绪为 1800 / 316 / 344ms；相同配置进程重启后为 349 / 336 / 317ms。新目标的首组仍有秒级等待。[新身份摘要](playback-engine-batch20-fast-cold-summary.json)、[重启摘要](playback-engine-batch20-fast-restart-summary.json)
- iOS 区间 9/9、三槽与供数恢复 8/8、原生 Feed 抢占/回滚/缓冲恢复 15/15 通过。[区间](playback-engine-batch20-ios-range-summary.json)、[三槽](playback-engine-batch20-ios-three-summary.json)、[Feed](playback-engine-batch20-ios-native-summary.json)
- 根包 204、示例 113、Python 88、真实 HTTP 检查以及 Swift 范围、磁盘、水位、纹理检查通过；双端 Dart 分析无问题。新增两项尾部探测取消/不阻塞提交的单元回归。Feed 摘要缓存范围改为读取原始诊断，不再固定报告历史的仅内存范围；不据此追加磁盘重启验收结论。

## 交付与后续

[2010 交付清单](playback-engine-batch20-artifacts.json) 记录普通入口包、竖屏截图、源码与证据摘要。元数据仍为本地 15 条分组加载，宿主 `loadPage` 接口、顶部刷新、尾页上拉检查和 Flutter 信息层契约保持，未宣称接入 Housebell 服务端分页。

公网源建立、完整 preroll 与供数恢复仍有长尾；下一批需围绕实际响应分段、码率/网络预算与可用播放版本继续处理。双端真机、长时弱网、屏幕实际显示与声学音频门禁仍待完成。`performanceAcceptance=false`、`physicalDeviceAcceptance=false`。
