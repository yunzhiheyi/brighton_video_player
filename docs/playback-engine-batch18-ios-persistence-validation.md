# 第十八批：iOS 持久缓存与缓冲双水位

2026-11-29。本批让已下载的起播片段在应用进程重启后仍可复用，并在当前视频缓冲下降时撤销额外数据预取。普通入口演示构建号 2008，保留 Housebell 原始视频和竖屏上下滑动。

## 持久缓存

- 32MiB 内存缓存之外，新增应用 Caches 下的 256MiB 磁盘缓存；起播/尾部独立 64MiB，正文 192MiB，各自 LRU，7 天未访问过期。系统可以清理 Caches。
- 仅原子写入已通过响应验证的完整 64KiB 片段及精确 EOF 片段。读取检查版本、资源身份、偏移、长度和 SHA-256；损坏、过期、目录不可用均作为 miss，按原有协议尝试网络。运行中目录被清理后可恢复写入。
- 身份绑定资源摘要、强 ETag 和总长，源 URL、请求头和 lease token 不落盘。请求 URL 过期仍可读取当前访问授权内的缓存；权限或版本不同不能串用缓存。
- 磁盘 I/O 在独立队列，至多保留 32 个待写片段；每次只调度一个写入，新读取可越过旧写入队列。诊断只等待查询前已提交的写入，后续持续供数不延长该屏障。
- `cachedBytes` 是内存/磁盘片段的并集，额外报告 `memoryCachedBytes`、`diskCachedBytes`、`diskReadBytes` 和 `diskResidentBytes`。磁盘片段完整性在实际读取时检查，缓存覆盖不等于已解码或屏幕呈现。

## 水位与冷起播

数据预取默认在缓冲达到 5 秒后启动，低于 1.5 秒停止，恢复至高水位后再尝试。剩余时长短时，高水位为 `min(5000, max(200, remainingMs * 0.8))`，低水位为 `min(1500, highMs * 0.3)`；末尾不足 200ms 不启动数据预取。暂停、seek、后台、资源降级和最新选择仍优先取消旧工作。在途预取每 200ms 复查水位，不只在开始时检查一次。

选中冷路径的前向缓冲偏好为 0.5 秒，首帧接管后提高到 6 秒，待机维持 2 秒。这是 AVPlayer 的偏好，不能保证系统严格按该时长加载，参见 [Apple 文档](https://developer.apple.com/documentation/avfoundation/avplayeritem/preferredforwardbufferduration)。

冷路径已有至少 250ms 有效缓冲（剩余不足时取剩余时长）时，可以结束 preroll 等待，进入原有静音取首帧流程。此时回执仍是 `source_ready_not_output`，不冒充 L3。显示和声音授权仍要求正确资源/代次的实际新纹理及消费回执，取帧失败则回滚；邻近 L3 的严格 preroll/解码验证不变。

## 持久缓存与水位检查

| 检查 | 本轮结果 |
| --- | --- |
| 实际应用进程重启 | 写入进程 PID 87178，读取进程 PID 87629；两个 MP4 的初始内存覆盖均为 0，磁盘保留完整文件；请求地址已过期时直接从磁盘起播并持续推进，未先用预取搬回内存。就绪观察 1454 / 174ms，首个原生实例仍有冷初始化成本。[写入](playback-engine-batch18-disk-seed.json)、[重启读取](playback-engine-batch18-disk-restore.json) |
| 双水位取消与恢复 | 160 秒素材、首段供给后停供 6 秒；远处预取延迟响应头 8 秒。达到高水位后启动，启动约 4.46 秒后缓冲下降且预取已退出，早于网络超时；恢复高水位后重新请求。实测取消间隔 4455ms。[报告](playback-engine-batch18-watermarks.json) |
| 数据头命中 | 同源延迟响应头 3 秒，已预取项 131ms，未命中项 3148ms。[报告](playback-engine-batch18-ios-data-head.json) |
| 最新选择抢占 | 旧播放与远处预取占用两连接时，新选择就绪 208ms。[报告](playback-engine-batch18-ios-data-priority.json) |
| 文件与队列故障 | 独立进程恢复、身份/版本/长度隔离、校验失败修复、拒绝半片段、两组容量淘汰、目录清理后的恢复、读取越过旧写入、不可用存储回退，以及水位滞回/短片/冷缓冲门槛均通过 `tool/check_ios_disk_cache.sh` |

## 真实 Housebell 快滑与到底返回

没有预先等待邻近准备完成。首先访问全新缓存身份时，第 12 条初始化未收到视频数据，完整冷轮为 **11 通过 / 1 失败 / 17 未执行，计划 29**，见 [失败原始报告](playback-engine-batch18-housebell-cold-failure.json)。不能把随后已有部分缓存的轮次称为全冷基线。

随后完成同一身份列表，再启动新应用进程复测：

| 轮次 | 结果与观察 |
| --- | --- |
| 首次完整通过，含此前保留的部分缓存 | 15 次顺序播放 + 14 次倒序返回，29/29 持续推进至少 500ms，并取得接管后关联新纹理帧；返回中位 82.5ms，最慢 484ms。[报告](playback-engine-batch18-housebell-tail-bootstrap.json) |
| 进程重启后的完整列表 | PID 89357 → 90196，29/29 再次通过；返回中位 79.5ms，最慢 521ms，13/14 小于 500ms。首条就绪 963ms，其余顺序选中 70–484ms；进度推进及后续目标帧观察通过。[报告](playback-engine-batch18-housebell-tail-restart.json) |
| 新缓存身份快滑 | 100 / 200 / 300ms 手势间隔，各组最终选中均播放且输出后续目标帧；停滑到就绪观察为 2600 / 344 / 327ms。[摘要](playback-engine-batch18-ios-fast-cold-summary.json) |
| 同配置进程重启后快滑 | 三组为 332 / 1299 / 360ms；1.3 秒长尾的源建立/初始化为 1219ms，队列等待 1ms，准备 40ms，交接 21ms。该轮并不保证每个最终目标都已完整缓存，也不是同目标受控 A/B。[摘要](playback-engine-batch18-ios-fast-restart-summary.json) |

上述是 Debug 模拟器和测试观察耗时，不是屏幕物理首帧或真机 P95。新纹理提供与原生声音授权核对，不替代物理显示和声学验证。真实素材在初始化、缓冲和网络供数上仍有长尾，`performanceAcceptance=false`，`physicalDeviceAcceptance=false`。

## 回归与边界

根包 204 项、示例 111 项、HTTP 16 项、Python 88 项通过，双端分析无问题。iOS 区间 9/9、三槽 8/8；公开组件的刷新、分页、Flutter 信息层、播放及暂停 seek 回归见 [组件报告](playback-engine-batch18-ios-component.json)。同时修复缓存快速接管后、新视频时长尚未由 250ms 轮询发布而暂时禁用进度拖动的竞态；组件回归增加立即核对当前条目和真实时长后再拖动的检查。原始失败和后续成功分开保留。

原模拟器两次在运行/启动期间变为关闭状态；独立设备首次区间冷流检查也出现过超时，随后完整 9 项通过。记录见 [中断](playback-engine-batch18-ios-range-interrupted.json)、[独立设备首轮](playback-engine-batch18-ios-range-first-isolated.json)。长视频水位首轮的 512KiB 供给没有在初始阶段达到高水位，未覆盖目标取消路径，调整为 576KiB 后验证，原记录见 [首轮水位样本](playback-engine-batch18-watermarks-fixture-initial.json)。

公网探测中，首条 256KiB 头/尾响应分别约 2.88 / 3.04 秒；第 12 条另一次 64KiB 响应约 2.06 秒。这些是瞬时网络观察，不能保证后续可用性或把全部耗时归因于 CDN，见 [头尾探测](playback-engine-batch18-cdn-probe.json)、[第 12 条探测](playback-engine-batch18-cdn-source11-probe.json)。更早的 [首条准备失败](playback-engine-batch18-housebell-tail-initial-failure.json) 和 [冷缓冲门槛前失败](playback-engine-batch18-housebell-before-buffer-gate.json) 也保留。

本批没有宣称彻底消除首次公网加载或每次快滑等待。下一步继续围绕未命中供数、原生源初始化和实际可用码率预算处理长尾，再做弱网长时间与真机验收。元数据接口仍由宿主 `loadPage` 接入；演示本地分组供应 15 条原始视频，末尾上拉检查、顶部刷新和 Flutter overlay 契约保持。普通入口包及源码摘要见 [交付清单](playback-engine-batch18-artifacts.json)。
