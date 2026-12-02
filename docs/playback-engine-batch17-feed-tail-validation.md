# 第十七批：尾页返回、独立数据窗口与缓存保留

2026-11-29。普通入口构建号 2007，Housebell 15 条真实视频，竖屏上下滑动。沿用 AVPlayer / Media3，不依赖 TTVideoEngine。

## 修复与交互

- 尾页上拉达到 48px 时调用公开控制器 `checkTail()`，产生 `isTailCheck=true` 的 `loadPage` 请求。即使 `hasMore=false` 也允许明确的再次检查，每次手势只发一次。空结果提示“暂时没有更多视频”；新结果去重追加，保留当前视频；空响应未返回游标时保留旧游标。自动阈值分页仍遵守 `hasMore`。
- 已复现到底后立即反向拖动仍停在第 15 条：iOS 底部回弹吞掉反向手势。现在仅底部钳制边界，顶部保留刷新手势。刷新取消迟到分页，播放控制不因空页重置。
- Flutter 信息层继续通过 `overlayBuilder` 接入；横向进度拖动与竖向翻页协同。加载时保留播放器/封面，底部 2px 细线，等待超过 1.2 秒才显示一条准备画面提示。实际播放时钟推进时不因底层 keep-up 标志误报加载。
- Android 将当前播放、待机和暂停传输分开；待机软门槛与 128KiB 加载检查点使旧任务及时让出供数。原生生命周期方法显式转发，避免 Media3 Java 默认兼容方法异常。

演示元数据仍从本地 15 条素材分组供给，末尾检查会调用插件 loader，但没有接入 Housebell 网站的分页后端。宿主通过 `loadPage` 接自己的真实 API；组件负责请求时机、游标、取消、去重和展示。

## 数据与播放器分离

保留最多三个原生播放器。额外数据窗口取当前方向第 2–4 条的数据头，每条最多 256KiB，串行一个传输，不创建额外解码器。身份由资源摘要、ETag 和长度共同约束。暂停、seek、后台、缓冲停滞、资源降级、退出及新选择撤销无关数据任务；仅恰好成为新选中项的在途数据头可继续，其后丢弃过时窗口。关闭时先撤销声音授权，再等待数据释放。

iOS 将预取 HTTP 窗口放大到至多 256KiB，仍以完整 64KiB 片段发布；播放消费者加入共享传输时提升优先级。32MiB 总缓存上限保持，拆为 20MiB 起播/尾部和 12MiB 正文两组 LRU，降低看完列表后起播元数据被正文淘汰的概率。不是持久缓存。

## 验证结果

| 检查 | 结果与证据 |
| --- | --- |
| 真实 Housebell 尾页返回 | 顺序 15 次、倒序 14 次，29/29 持续推进至少 500ms，且收到与请求资源/票据关联的接管后新纹理帧；最多 3 个播放器，单音频授权。见 [原始报告](playback-engine-batch17-housebell-tail-reverse.json) |
| 返回等待 | 14 次就绪观察为 95、79、98、504、98、3693、160、75、67、484、82、76、71、5263ms；中位数 96.5ms，11/14 小于 500ms，仍有秒级长尾 |
| 可控数据头命中 | 同源延迟响应头 3 秒：iOS 命中 225ms / 冷项 3231ms，Android 命中 171ms / 冷项 3167ms；iOS 256KiB 预取只发 1 次 HTTP。见 [iOS](playback-engine-batch17-ios-data-head.json)、[Android](playback-engine-batch17-android-data-head.json) |
| 两连接占用后的抢占 | 旧播放停供与远处慢预取同时占用连接，新选择撤销远处任务后 iOS 186ms / Android 255ms 就绪。见 [iOS](playback-engine-batch17-ios-data-priority.json)、[Android](playback-engine-batch17-android-data-priority.json) |
| 缓存压力 | 累计传输 67193055 字节，驻留 32590047 字节，小于 32MiB；15 个身份起播与末尾数据在禁止联网时均从缓存读取。见 [报告](playback-engine-batch17-cache-pressure.json) |
| 真实快滑 | 100/200/300ms 手势间隔各一组，无等待预载前提；iOS 就绪观察 2253/344/362ms，Android Profile 为 3162/339/365ms；双方各 3/3，后续目标帧与原生进度通过。见 [iOS](playback-engine-batch17-ios-fast-swipes-summary.json)、[Android](playback-engine-batch17-android-fast-swipes-summary.json) |
| 回归 | 根包 204 项、示例 110 项、HTTP 16 项、Python 87 项、Swift 策略检查通过；双端 analyze 无问题。iOS 区间 9/9、三槽 8/8，Android 三槽 9/9；iOS 组件刷新/分页/播放与暂停 seek 通过 |

尾页故障前记录保留于 [修复前报告](playback-engine-tail-reverse-before.json)。公网多轮耗时受缓存和网络变化影响，不能作为受控 A/B。`readyMs` 在测试手势结束后开始观察，且为模拟器；新纹理帧是解码/提供证据，不等同于屏幕物理呈现、声学音频或真机首帧验收。

## 剩余任务

优先补齐 iOS 原生持久缓存、按素材起播需求调整数据预算及高低水位供数策略，继续观察公网冷项和返回长尾。不能据上述命中实验宣称全部快滑均达到 100–300ms；本批 `performanceAcceptance=false`、`physicalDeviceAcceptance=false`。低端真机、弱网长时间运行、实际 Flutter 业务 API/页面接入及发布门禁继续待完成。

官方五项策略和现有差距见 [策略对照](ios-short-video-strategy-audit.md)。普通入口演示、源码摘要和检查分母见 [交付清单](playback-engine-batch17-artifacts.json)。
