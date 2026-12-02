# 第十九批：iOS 冷供数、元数据初始化与首帧交接

2026-11-29。本批处理后台传输占连接、MP4 尾部元数据引起初始化长尾，以及冷帧交接后播放时钟停住的问题。Housebell 保持原始素材、竖屏整页上下滑动，未改变 Flutter overlay、进度拖动、刷新和分页契约。

## 实现

- 播放读优先：已满足短读的后台剩余下载可以让出连接；取消确认前仍占用原任务槽，保持最多两个网络任务。只保留已验证的完整片段，不把半片段当命中。远处读取不再排在尚未到达该偏移的顺序传输后面。
- iOS 数据预取先读最多 256KiB 头部，通过顶层 MP4 box 长度跳过 mdat，必要时再取一个最多 256KiB 元数据窗口。支持 32/64 位长度与边界检查；不扫描完整视频，也不保证一次涵盖任意 moov。单源最多 512KiB，三个数据窗口仍串行且不额外创建播放器。Android 预算保持 256KiB。
- 冷帧交接必须等待 preroll 完成，并在暂停状态抓到目标 ±200ms 内的真实 CVPixelBuffer，再启动原有 2 秒纹理消费等待。视频轨道稍晚于音轨时，尝试目标、目标 +100ms、目标 +200ms，仍检查实际帧 PTS。消费前不启动播放时钟，不授予声音；冷帧不冒充 L3。
- 取消未完成 preroll 的旧捷径已移除。只有缓冲或视频帧就绪，仍可能没有完成音视频预备，曾出现画面交接成功而时钟一直为零。代次、权限、暂停、回滚和最新选择取消继续生效。
- 传输空闲超时从 5 秒调整至 8 秒，单请求资源上限仍为 15 秒；Dart 初始化仍为 12 秒、传输重试最多两次。最新选择立即取消旧等待，不依赖网络超时。
- 增加初始化元数据/原生就绪/输出就绪分段耗时，以及供数排队、响应头、首字节、HTTP 状态和错误码。`snapshot(includeRanges: true)` 按需附加当前供数诊断，默认轮询不增加范围统计 I/O，诊断失败不阻断恢复或释放。

## 可控复现

| 场景 | 结果 |
| --- | --- |
| 两个短读已结束，后台余量占满两连接 | 第三个播放读取修复前约 4032ms，修复后约 3ms。[之前](playback-engine-batch19-range-priority-before.json)、[之后](playback-engine-batch19-range-priority-after.json) |
| 同源远处读取挂在慢顺序传输后 | 修复前约 4029ms，修复后约 2ms。[之前](playback-engine-batch19-range-far-before.json)、[之后](playback-engine-batch19-range-priority-after.json) |
| 尾部 moov 延迟 1.2 秒，先预取头部 vs 头部加元数据 | 就绪观察 1490ms → 140ms，包含解码和真实纹理消费；额外网络延迟被移到有界预取阶段，并非网络成本消失。[报告](playback-engine-batch19-bootstrap.json) |
| 首次响应头延迟 6 秒 | 6215ms 成功起播且时钟继续推进；另一个慢源可被最新已准备目标在 207ms 内抢占。取消元数据阶段保留原先完整的 262144 字节头部。[同一报告](playback-engine-batch19-bootstrap.json) |
| 视频轨道比音轨晚 100ms | 零点选择取得实际 PTS 183.35ms 的目标帧，并真实继续播放；没有用移动时钟追首帧。[报告](playback-engine-batch19-shifted.json)、[轨道检查](playback-engine-batch19-shifted-fixture.json) |

上述为实际 Foundation URLSession/区间存储或 iOS 模拟器 AVPlayer 回归，不是仅模拟 Dart 返回值。受控延迟的结果不能替代公网表现。

## 真实 Housebell 连续播放

采用本批全新缓存身份，15 条顺序选中，再到底上拉检查空页，随后倒序返回 14 次。29/29 均继续推进至少 500ms，并取得对应资源的接管后新纹理帧；原生播放器最多三个。冷轮顺序就绪为 2137–15491ms，首条 11783ms；倒序返回中位 76.5ms、最慢 157ms。[冷轮](playback-engine-batch19-housebell-tail-cold.json)

同一身份在新应用进程中再跑完整列表，29/29 通过；首条 1212ms，其余顺序 67–154ms，倒序返回中位 78.5ms、最慢 101ms。两进程 PID 5721 → 7119，合计 58 次持续播放和后续新帧检查。[进程重启](playback-engine-batch19-housebell-tail-restart.json)

初次真实快滑三组均完成播放和新帧检查，就绪观察为 1852 / 329 / 315ms。但 100ms 组首个实际间隔达到 329ms，超过严格手势门限，不能计作完整的 100ms 快滑验收。[保留记录](playback-engine-batch19-fast-jitter.json)。重启后严格 100/200/300ms 手势回归三组通过，就绪观察 317 / 319 / 381ms，实际原生时钟均推进并取得后续目标帧。[原始记录](playback-engine-batch19-fast-restart.json)、[核验摘要](playback-engine-batch19-fast-restart-summary.json)。不同缓存状态不作为受控 A/B。

首轮冷帧尚未就绪导致交接回滚、第二轮虽然交接成功但时钟不走的两个故障均保留：[冷帧失败](playback-engine-batch19-housebell-cold-failure.json)、[时钟失败](playback-engine-batch19-housebell-second-failure.json)。修复后使用新的缓存身份重新验证，没有沿用这两次的局部缓存冒充全冷轮。

## 回归与交付

完整静态检查、根包 204 项、示例 111 项、Python 88 项、真实 HTTP 检查及 Swift 策略/磁盘/纹理检查已通过。本批新增 MP4 元数据边界、后台连接让出、远处读取、暂停冷帧及撤销的针对性检查。最终 iOS 区间 9/9、三槽与供数恢复 8/8 通过，见 [区间摘要](playback-engine-batch19-ios-range-summary.json)、[三槽摘要](playback-engine-batch19-ios-three-summary.json)。

区间回归首轮有两项失败：冷流首帧观察超时、演示入口按钮缺失。该次命令遗漏 `IOS_RANGE_PREROLL` 演示开关；按钮缺失可由此解释，首帧超时不直接归因于该开关。带正确开关的后续完整 9 项均通过，未放宽首帧观察门限。[保留报告](playback-engine-batch19-range-missing-flags.json)。

普通入口竖屏演示构建号 2009，包、截图和最终回归清单见 [交付记录](playback-engine-batch19-artifacts.json)。演示元数据仍为本地 15 条分组加载；宿主可接 `loadPage` API，不能宣称已接入 Housebell 服务端分页。

公网完全未命中时仍有秒级等待，首次原生实例亦有初始化成本；本批解决特定阻塞、初始化元数据和冷帧交接问题，没有达成所有快滑/冷源均毫秒级。`performanceAcceptance=false`、`physicalDeviceAcceptance=false`；弱网长时滚动、带宽/码率自适应和双端真机实际画面与声音仍待验收。
