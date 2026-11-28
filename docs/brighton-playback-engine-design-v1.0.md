# Brighton 播放引擎方案 v1.0

日期：2026-11-28。适用工程：brighton_video_player。状态：架构评审稿，参数与性能目标待真实七牛资源及真机基线验证。

本文面向 Flutter Android/iOS 点播：七牛对象存储 + CDN、相邻视频滑动切换、进度拖动快速恢复。Web/桌面通过独立后端扩展，不将移动端结论直接套用到所有平台。

## 1. 建议采用的总体路线

建设“播放调度引擎 + 原生播放后端 + 统一资源缓存 + 云端媒体规范”。Flutter 保留界面与手势；纯 Dart 内核负责意图、预算、会话和策略；Android 使用 Media3/ExoPlayer，iOS 使用 AVFoundation，补齐预载接管、首帧事件、目标位置预取和缓存控制。

现有 brighton_video_player 继续作为 UI 与兼容入口。先接入适配器，再逐步下沉性能关键路径，保留旧实现作为灰度对照及回退路线。引擎不自行实现视频编解码器。

“无感”应定义为：目标视频的真实内容已经准备好，滑动时及时显示并继续推进，音频归属正确、无黑屏和错帧。仅用封面或上一条画面遮挡等待，不能算播放成功。

命名约定：业务里的视频 A、视频 B 是相邻内容；参考图中的 A 段、B 段是数据预热与解码预热。本文使用 L0–L3 表示准备程度，避免混淆。

### 尚未确认的业务条件

- 主资源是 MP4、HLS，还是二者混合；视频通常时长、分辨率、峰值码率与 GOP。
- 主要播放区域、运营商和目标机型；是否包含直播、DRM、付费离线内容。
- 业务现有 A/B 滑动页面的实现。本次检查的组件仓库没有该页面或参考图中的 stream_kernel。
- 七牛 CDN 域名、鉴权、缓存键、Range 回源的实际配置；当前没有读取账户设置或测量真实资源。

默认按 Android/iOS、普通点播、MP4/HLS 混合、同屏仅一个有声视频设计。以下阈值是首轮实验值，不是已测成绩。

## 2. 两张参考图的取舍

| 参考设计 | 结论 | 本工程的落地方式 |
| --- | --- | --- |
| PlaybackEngine + EngineConfig 统一门面 | 采用 | 业务只提交播放意图、相邻列表和位置，配置集中管理 |
| 纯 Dart 决策、配置、生命周期、诊断 | 采用边界 | 策略可纯 Dart 单测；解码器、Surface、播放器与 I/O 在平台适配器后面 |
| 先元数据/清单，再媒体预取，再解码 | 采用 | L0–L3 分级就绪，不能把下载成功等同于可显示 |
| 在途合并、TTL、任务代次 | 采用 | 资源级去重 + 会话/跳转代次 + 订阅者引用计数 |
| 预载槽 matches → take → play | 采用 | 对同一个已准备会话移交所有权，避免重建播放器 |
| 单预载槽 | 调整 | 默认一个当前会话 + 一个下一条预载会话；上一条保留数据，低端机降级为单解码器 |
| onTapDown 触发，onTapCancel 取消 | 扩展 | 同时接入滑动方向、速度、可见比例、停留时间；取消自己的订阅，不能误杀共享请求 |
| 固定 5 分钟 TTL | 调整 | 元数据版本、播放 URL 过期、权限范围分别管理，TTL 不得越过凭证有效期 |
| 固定离屏 720×405 | 不照搬 | 预载源与最终播放的码流一致，Surface 使用目标视频比例；是否离屏可产首帧须逐机型验证 |
| width > 0 就是“真首帧” | 纠正 | 宽高属于元数据；需要解码/渲染证据以及可见 Surface 的新帧确认 |
| 缓存命中 200、未命中 302 | 纠正 | 按请求语义返回 200/206/416；正常缓存缺失由同一数据通道补齐，302 不作为每个缓存缺失的默认流程 |
| 30 秒分桶续播 | 限制用途 | 可用于粗粒度缓存管理，实际起播/seek 必须按目标时间及关键帧定位 |
| RollingBuffer 滚动缓存 | 采用概念 | 使用有时间/字节预算的窗口，不无限铺片、不与播放器重复拉流 |
| “跳假 master” | 限制用途 | 只处理已确认的异常清单；不能跳过正常多码率 master、音轨及加密信息 |

图中其他工程的文件数量、真机稳定性及测试时间，只能视为对方项目的描述，不能作为本工程的性能证据。

## 3. 架构与模块职责

```mermaid
flowchart TD
  UI["Flutter 页面与手势"] --> E["PlaybackEngine"]
  E --> S["会话池与渲染租约"]
  E --> P["预热与 Seek 调度"]
  E --> Q["预算与 QoE 观测"]
  S --> B["PlayerBackend 接口"]
  P --> R["资源身份与共享加载"]
  B --> A["Android Media3"]
  B --> I["iOS AVFoundation"]
  A --> D["平台数据通道与缓存"]
  I --> D
  R --> D
  D --> C["七牛 CDN"]
  C --> O["七牛对象存储与转码产物"]
```

上图中的平台数据通道是统一契约，不表示 Android 与 iOS 共享同一份 native 文件格式，或强制每个平台都经过本地 HTTP 代理。

| 模块 | 负责 | 不承担 |
| --- | --- | --- |
| PlaybackEngine | activate、warm、seek、deactivate 的统一入口 | 绘制控件 |
| FeedCoordinator | 当前索引、方向、速度、候选项排序 | 直接创建播放器 |
| SessionPool | 当前/预载会话、租约转移、释放、资源降级 | 无限持有控制器 |
| ResourceResolver | 稳定资源身份、版本、签名更新、码流描述 | 每次起播都串行请求全部元数据 |
| WarmScheduler | 分级预热、并发、抢占、取消、预算 | 与当前播放争抢带宽 |
| SeekCoordinator | 时间到媒体依赖的定位、请求合并、最后目标生效 | 假设时间与字节线性对应 |
| ResourceStore | 字节区间/分片、原子写、版本校验、淘汰、pin | 将正在使用的数据直接淘汰 |
| PlayerBackend | 原生 prepare/play/seek、buffer、frame、surface 事件 | 业务列表决策 |
| EngineTelemetry | 首帧、恢复、卡顿、流量、内存、失败原因 | 以 initialize 完成时间冒充首帧 |

### 后端路线

| 路线 | 用途 | 决策 |
| --- | --- | --- |
| 现有 video_player + flutter_video_caching | 快速建立基线与兼容运行，复用现有 UI | 第一阶段保留，不能默认具备全部高级原生能力 |
| Android Media3 原生扩展 | 共享 MediaSource、PreloadManager、缓存数据源、精确事件 | 移动端优化主路线之一 |
| iOS AVFoundation 原生扩展 | AVPlayerItem 准备、preroll、输出就绪、原生资源加载 | 移动端优化主路线之一 |
| media_kit/mpv 或其他内核 | 桌面、特殊格式，或原生路线无法达到目标时的对照 | 独立实验，不因参考图使用 mpv 就直接替换全部内核 |
| 商业 SDK | 以同一资源/机型/测试口径对比成本和收益 | 可作为选型对照，不作为默认前提 |

## 4. 资源就绪等级与可见首帧

| 等级 | 完成内容 | 是否占解码器 | 允许宣称 |
| --- | --- | --- | --- |
| L0 描述就绪 | contentId、版本、URL、有效期、时长、候选码流 | 否 | 已获得播放信息 |
| L1 索引就绪 | MP4 索引，或 HLS 清单/目标分片与初始化依赖 | 否 | 能定位起播点 |
| L2 数据就绪 | 目标位置附近可连续解码的数据及必要音频/初始化依赖 | 否或仅源准备 | 已减少网络等待 |
| L3 输出就绪 | 对目标会话/码流/时间的解码输出已准备，输出目标可接管 | 是 | 可进行低延迟会话接管 |
| Visible 可见播放 | 当前业务项在可见 Surface 呈现目标帧，并继续推进 | 是 | 播放成功、计入可见首帧 |

Android 的 onRenderedFirstFrame 对 Surface/流切换后的首帧有用；尺寸、STATE_READY、prepare 完成均不是等价信号。该回调不保证每次普通 seek 都重新触发，seek 需补目标 PTS 的帧级证据。[S1][S2]

iOS 使用 AVPlayerLayer 时可观察 isReadyForDisplay；preroll 是管线预备，要求播放器处于适当状态，并不能单独证明 Flutter 已经显示了新画面。[S3][S4]

Flutter Texture 路线需由后端上报目标 pixel buffer/帧提交事件，再结合可见纹理与 Flutter 帧时序验证。不得把仅适用于 AVPlayerLayer 的标志直接当作所有渲染路线的完成信号。

首帧事件必须携带 mediaId、sessionId、operationId、surfaceGeneration、PTS。预载槽中早已产生的回调，不得误算成用户滑入后的可见首帧。

## 5. 滑动切换：当前会话 + 下一条预载

### 5.1 默认持有规则

| 内容相对位置 | 默认策略 |
| --- | --- |
| 当前 i | 唯一有声、最高带宽优先级、Surface 保持稳定 |
| 下一条 i+1 | 稳定方向后升到 L2；设备允许、预算充足时升 L3 |
| 上一条 i-1 | 暂停并短时保留索引/数据；反向滑动时提高优先级 |
| 下下条 i+2 | 仅 L0/L1 或少量受预算限制的预取 |
| 更远项目 | 元数据候选，不创建原生播放器 |

默认最多两个解码会话。发生 codec 不足、内存压力、发热或掉帧时，下一条退为 L2，当前播放优先。高端机也不默认开启三个以上解码器。

保留上一条的短暂解码器会占用同一个预算；需要优先反向切换时，应将其与下一条槽位进行替换，而不是悄悄增加第三个解码器。

### 5.2 触发与取消

- 首屏列表数据返回后，先取得第一条播放描述；当前播放未稳定时，只做轻预热。
- 中低速滑动且下一项进入预测窗口时，升至 L2；趋向提交或用户稳定停留时再升 L3。
- 快速连滑时跳过中间项，立刻取消过时候选的深预载；按最新意图准备目标。
- 初始实验可从 80–120ms 稳定意图窗口起步，结合页面位移和可见比例，不能等 onPageChanged 才开始准备。
- 用户反向滑动时，上一条优先；滑动取消时保持当前视频和音频状态。
- 当前缓冲不足、用户正在 seek、低电量/省流量/高温时，暂停低优先级预载。

### 5.3 A → B 的接管流程

1. A 播放期间，B 完成 L2 或 L3。B 不输出声音、不获取用户音频焦点、不推进用户观看进度。
2. 滑动动画中 B 的既有纹理/画面可提前准备；当前播放的 surface 不反复销毁重建。
3. 提交切换后，验证 B 的资源版本、码流、权限、起播点、会话代次与租约仍匹配。
4. 移交预载会话的所有权，不再调用一次全新的 initialize/open。
5. 将 B 绑定到最终可见输出。若替换 Surface 导致重新输出，需要重新确认可见帧，不能假设离屏帧永远可直接搬运。
6. A 静音/暂停，B 取得唯一音频所有权；B 的目标可见帧确认后再完成画面移交。
7. 回收 A 的解码资源或将其转为可回看的轻缓存，然后预热 C。

低级别命中时逐级补齐准备；完全未命中则走冷启动。所有路径共用一个状态机，不能演变成互不一致的两套播放器。

## 6. 进度拖动：围绕目标关键帧调度

### 6.1 区分预览与真正跳转

拖动过程中，时间标签与缩略图立即更新；可选低频预览，但不每移动一个像素就执行精确 seek。缩略图使用独立故事板/低成本图片资源，不额外启动完整视频解码会话。

手指松开时，立即提交最终目标，去掉现有 200ms + 50ms + 轮询的固定等待。任何限频发生在拖动预览阶段，不能无条件追加到最终提交之后。

### 6.2 一次最终 seek

1. 递增 seekGeneration，保存用户之前的播放/暂停意图；此前的回调失去状态提交权。
2. 暂停下一条预热/完整后台下载，将目标依赖提升为最高优先级。
3. HLS 根据实际清单累计时长、序号、初始化段、加密依赖和 discontinuity 定位；MP4 根据 sample/keyframe 索引定位，不使用文件大小 × 时间比例估算 VBR 字节位置。
4. 请求目标前一个必要关键帧到目标后约 2–4 秒的最小连续依赖，命中本地缓存则直接复用。
5. 执行后端 seek；有能力的平台取消旧原生 seek，否则串行并仅保留最后目标，避免队列无限增长。
6. 验证目标时间附近的实际解码输出与当前代次。回调完成、播放时间变量变化和帧真正出现分别打点。
7. 按用户原意图恢复：原来暂停则继续暂停，原来播放才恢复播放；不得由过时任务强制 play。
8. 当前可连续播放预算恢复后，再恢复相邻视频预取。

### 6.3 快速定位与准确定位

提供 FastPreview 和 Accurate 两种模式。快速预览可接受相邻同步帧；最终松手默认采用准确模式，必要时从前一个关键帧解码到目标帧。产品若允许落在附近关键帧，需要明确展示与验收误差，不能偷偷将 63 秒请求改成 60 秒播放。

iOS 的 seek tolerance 可以交换速度与精度；零容差可能增加解码耗时。该选择通过后端能力与配置表达，不硬编码成所有场景都零容差。[S5]

缓存管理的 30 秒桶不能决定实际 seek 起点。对长 GOP 文件，客户端缓存再快也仍需解码依赖帧，应首先优化媒体产物。

## 7. 缓存、下载与本地代理

### 7.1 一个资源加载入口

播放器实际读取与预取必须使用同一份可复用数据，或能够可靠移交同一个 MediaSource/AVPlayerItem。禁止“Dart 先下载一份、原生播放器又用另一个 URL 独立再下载一份”的伪预加载。

Android 优先使用共享的 Media3 加载器、数据源与缓存。DefaultPreloadManager 和播放器应由同一个 Builder 构造，并在激活时取出预载 MediaSource；不能为每个列表项分别创建互不共享的加载栈。[S6]

iOS 采用分格式策略：MP4 可实验 AVAssetResourceLoaderDelegate + 原生共享加载器/区间缓存；HLS 先依靠 AVFoundation 自身准备和 preroll 获得收益。ResourceLoader 不等同于能够无改造透明拦截所有原生 HTTP/HLS 子请求。[S7]

如需跨会话精确复用 HLS 分片，再评估经过协议验证的本地代理或专门缓存后端。不能把离线 HLS 下载能力直接等同于实时预取可无缝共享。iOS HLS 的缓存接入作为独立技术验证关口。

### 7.2 缓存身份与一致性

建议身份字段：tenant/permissionScope + contentId + assetVersion + rendition + audioTrack + resourceKind + segmentId/byteRange。

- 请求 URL 与缓存身份分离。签名刷新可以不使相同版本的媒体重新下载，但必须保持权限校验与访问范围隔离。
- 不统一删除所有 query 参数；影响转码、清晰度、内容版本的参数必须进入身份。
- 对同名覆盖资源，依靠不可变版本路径与 ETag/对象版本防止混用新旧区间。
- HLS init、音视频片段、加密相关数据分别识别；受保护密钥的缓存遵循授权策略。
- .tmp 写入完成、校验长度/版本后再原子发布；崩溃后的半文件不算命中。
- 以“字节/区间/时间窗口可用”表达状态，不用 cacheSegments=9999 代替实际完整性。

### 7.3 窗口与预算

| 对象 | 首轮实验值 | 约束 |
| --- | --- | --- |
| 当前前向缓冲 | 8–15 秒 | 同时受字节与码率预算限制，非固定预取整文件 |
| 当前回看数据 | 3–5 秒 | 解码后缓冲与磁盘字节缓存分别核算 |
| 下一条数据 | 起播点后约 2–4 秒 | 当前余量不足时暂停，按实际码率计算成本 |
| 起播点 | 通常 0，续播时为目标位置 | 不能始终只缓存文件开头 |
| 单项预取字节上限 | 首轮 1–2MB | 高码率视频可能达不到 L2，此时如实标记部分完成 |
| App 编码媒体内存缓存 | 约 32MB 起步 | 不包含 native 解码、GPU、播放器缓冲；总预算独立监测 |
| 磁盘缓存 | 约 512MB 起步 | 可配置，当前读取区间 pin，淘汰不堵塞首帧 |
| 原生解码会话 | 标准最多 2，低端最多 1 | codec 能力与运行压力决定降级 |
| 推测下载并发 | 标准 1 路起步 | 给当前播放/seek 预留带宽与可取消通道 |

2Mbps 视频预取 3 秒约需 0.75MB（不含协议及音频额外开销）；8Mbps 的同一窗口约需 3MB。因此只按秒数分配，不按字节设上限，会放大内存和流量。

内存预算计算包含应用堆、编码媒体缓冲、native 解码器、输出帧队列和 GPU 纹理。不能仅凭 Dart heap 很小就认定引擎低内存。

### 7.4 请求优先级与取消

P0：当前缺口、最终 seek、必要签名/初始化依赖；P1：当前前向连续缓冲；P2：下一条 L2/L3；P3：更远候选、故事板、显式离线下载的低优先阶段。

相同资源请求在途合并。两个订阅者共用一段下载时，取消一个仅解除它自己的租约；最后一个订阅者退出后，才能取消底层网络任务。超时包裹不等于传输取消，必须将 cancel token 传播到网络层。

预取浪费统计已下载但在会话窗口内没有被实际播放消耗的字节，并与 CDN 账单流量分别观测；只看预取命中率不足以评估成本。

### 7.5 保留本地 HTTP 代理时的硬要求

- 绑定 loopback；预载与播放请求的鉴权、Range、缓存身份保持一致。
- 对普通完整 GET、范围 GET、越界 Range 分别正确实现 200、206 与 416。HEAD、Content-Length、Content-Range、If-Range/版本验证及尾部边界需测试。[S8]
- 缺失区间由代理请求 CDN 并流式补齐；缓存命中不能凭空宣告未持有的数据完整。
- 302 会引入另一条资源加载路径，可能使后续请求绕开缓存，只保留为经过测试的异常降级方案。
- 丢弃任务前停止上游传输与文件写入；代理退出/后台恢复要可诊断。
- “本地代理失败回源”指客户端绕过本地代理直连原 CDN URL；“CDN 回源”指七牛边缘节点访问对象存储。两者分别打点，不向客户端下发私有源站管理凭证。

## 8. 七牛云侧的配套规范

### 8.1 上传后生成面向播放的产物

| 项目 | 建议 | 作用 |
| --- | --- | --- |
| MP4 | moov 前置、可按区间读取、内容版本化 | 减少起播前额外读取尾部元数据 |
| 视频编码 | H.264 + AAC 作为广泛兼容基线；其他编码按硬件支持灰度 | 平衡解码负担、画质与带宽 |
| GOP | 首轮比较 1 秒与 2 秒，实际关键帧间隔需验证 | 控制 seek 解码依赖；短 GOP 同时可能增加码率 |
| HLS | 标准切片先测 2 秒与 4 秒；可单独设置首片 1–2 秒 | 减小首播与随机定位的传输粒度 |
| 多清晰度 | 例如 360p/540p/720p/1080p；按内容质量设码率 | 在带宽/设备预算内提供稳定播放 |
| 多码率同步 | 对齐时间轴与关键帧/分片边界 | 为中途切换与缓存身份提供一致性 |
| 封面/故事板 | 独立轻量产物，标记生成版本与时间轴 | 预览不抢视频解码器 |

七牛文档明确指出 moov 后置和过高码率可能导致加载慢；转封装可以前置元数据，但不会自动把长 GOP 变短，后者通常需要重新编码。[S9]

七牛 HLS 文档的普通 segtime 范围从 2 秒起，首片另有 segFirstTime 配置。因此不默认提出“七牛所有 HLS 分片直接设成 1 秒”的方案。[S10]

MP4 与 HLS 先并行作为对照产物：短视频可从 faststart MP4 起步，较长内容和自适应需求评估 HLS。以同一内容、相近感知画质、相同设备/网络做取舍，不把格式名称当作速度保证。

### 8.2 CDN 域名与缓存配置

- 确认 App 使用已配置的 CDN 播放域名，而不是拿对象存储管理/临时测试地址作为正式播放路径。
- 对 MP4 验证 Range 回源开启，并实测首段、中段、尾段、越界请求；不能只检查控制台开关。[S11]
- 使用不可变资源版本路径，再为点播清单及媒体产物设置合适缓存规则；不对正在变化的清单沿用不可变媒体的长缓存。
- 检查缓存键：七牛支持保留/忽略全部或指定参数。只调整已确认不改变内容的签名参数，并核对 CDN 鉴权在缓存命中时仍按业务要求执行；缓存键配置与去参数回源是两项不同配置。[S12]
- 重点统计 CDN 边缘命中、回源耗时、首字节、状态码、各运营商及地域；中国和新加坡分别验收。
- 热点资源发布时可按预算做 CDN 预取，客户端预热与 CDN 节点预取分别计量。[S13]
- HTTP/2 可作为协议协商测项；HTTP/3 是否可用需结合实际服务和客户端验证。普通请求预热不保证与原生播放器共享连接池，必须观察真实播放请求。

### 8.3 播放描述接口

建议业务接口一次返回：contentId、assetVersion、duration、各 rendition 的 URL/codec/width/height/bitrate、expiresAt、poster/storyboard、可选索引位置、权限范围、服务端 requestId。

首屏不要串行依赖“详情 → 再取视频地址 → 再取时长 → 再准备播放器”。现有后端能在列表返回安全播放描述时先合并；签名将过期时按资源去重刷新，不能给每个分片都额外调用业务接口。

清晰度自适应使用带宽估计、缓冲余量、屏幕与设备解码能力，设置升级滞后避免反复抖动；已预载 720p 的会话不能在接管瞬间强行按 1080p 处理。HLS 尽量复用后端自适应，MP4 的换码流需要显式准备与时间轴对齐。

## 9. 会话状态、代次与音画所有权

```mermaid
stateDiagram-v2
  [*] --> Idle
  Idle --> Preparing: warm 或 activate
  Preparing --> DataReady: 索引与目标数据就绪
  DataReady --> OutputReady: 解码输出就绪
  OutputReady --> Playing: 可见租约激活
  Preparing --> Playing: 冷启动补齐后激活
  Playing --> Seeking: 最新 seek
  Seeking --> Playing: 目标画面就绪
  Playing --> Paused: 用户暂停或失去可见租约
  Paused --> Playing: 用户继续或接管
  Preparing --> Failed: 加载失败
  Seeking --> Failed: 无法恢复
  Failed --> Preparing: 有界重试
  OutputReady --> Released: 淘汰或压力回收
  Paused --> Released: 生命周期结束
  Playing --> Released: 离开播放范围
  Released --> [*]
```

状态图表达主干，不替代完整转换表；实现还需覆盖从任意准备态取消、暂停态 seek、回源恢复及所有状态释放。

每个操作至少携带：engineId、sessionId、contentVersion、operationId、leaseId、seekGeneration、surfaceGeneration。用户滑到 C 之后，B 即使下载完成，也只能更新可共享缓存，不能重新夺取画面/音频控制权。

全引擎只有一个 active audio lease。B 的 volume=0 不等于没有申请音频焦点，应在后端明确配置预载音频行为。切换中用户暂停、来电、后台、耳机事件也必须保持最终用户意图。

释放时先撤销租约/推进代次，再解绑 UI/Surface、取消专属任务、归还共享资源、释放 decoder。dispose 必须幂等；原生异步完成后发现代次失效，释放自己的产物，不写入新会话。

## 10. 对外接口与目录建议

以下是接口设计草图，不是已经可运行的 SDK：

```dart
abstract interface class PlaybackEngine {
  Stream<EngineEvent> get events;
  Future<PlaybackLease> activate(PlaybackIntent intent);
  WarmLease warm(PlaybackIntent intent, WarmLevel level);
  void updateFeed(FeedWindow window);
  Future<SeekResult> seek(PlaybackLease lease, SeekIntent intent);
  Future<void> deactivate(PlaybackLease lease);
  Future<void> updateConfig(EngineConfig config);
  Future<void> dispose();
}
```

activate 返回的是可取消的会话/渲染租约；可见首帧由事件单独确认。warm 返回独立租约，允许升级/取消，并暴露实际准备等级；不返回一个用 Future 完成就代表“秒开”的模糊布尔值。

| 建议位置 | 内容 |
| --- | --- |
| packages/playback_engine/lib/ | 纯 Dart：意图、会话状态、调度、预算、事件模型 |
| packages/playback_engine/test/ | 可控时钟/网络/播放器模型下的状态与取消测试 |
| packages/playback_backend_flutter/ | Flutter 桥接、后端能力声明、纹理/视图绑定 |
| packages/playback_backend_flutter/android/ | Media3 适配、共享加载、预载与输出事件 |
| packages/playback_backend_flutter/ios/ | AVFoundation 适配、preroll、分格式加载验证 |
| lib/src/ | 原组件兼容门面、控制器、UI delegate |
| example/lib/ | 单视频、Feed、Seek 压测与诊断页面 |

先在内部目录验证边界，再按复用价值拆包，不在首阶段同时重排全部目录和替换所有后端。

配置采用不可变快照和版本号。支持按平台/机型/网络远程覆盖，安全应用到新任务；缓存路径、后端种类、原生池大小等结构性配置在安全边界重建，不能播放中任意热改。

后端声明 capabilities，例如 supportsOutputWarmup、supportsSharedMediaSource、supportsByteRangeCache、supportsSeekCancellation、supportsFrameEvidence。缺失能力时降低准备等级并正确统计，不能静默冒充支持。

## 11. 当前工程的复用与迁移

以仓库已提交的 1.0.2 作为能力盘点基线。上一轮修复已产生工作区改动，但尚未完成依赖解析、完整测试和真机验证；这些改动不能直接标记为引擎已实现。

| 当前模块 | 处理方式 |
| --- | --- |
| BrightonVideoPlayer / UI delegate | 保留对外入口和皮肤接口，逐步消费引擎状态 |
| BrightonVideoController | 过渡为 session 的兼容门面，业务不直接持有多套原生控制器 |
| VideoCacheAdapter | 保留契约思想，扩展成可定位区间、可取消、有预算及完整性状态的资源能力 |
| bootstrap | 保留初始化去重，补配置版本、生命周期与能力探测 |
| 直连/代理策略 | 保留灰度对照；统一资源身份，避免预热与播放各自拉流 |
| 错误恢复 | 先验证修复，再接入会话代次与状态恢复；不能后台恢复后重新从 0 播 |
| 现有计时日志 | 升级为原生与 Flutter 关联的 QoE 事件，保留阶段耗时诊断 |
| 现有测试 | 保留基础回归，新增真实后端事件和协议测试 |

迁移采用相同样本的旧路线、新调度、原生增强三组对照；每一阶段单独开关，出现回归可回到已验证路线。先不将播放器 UI 重做与引擎性能改造混为一次发布。

## 12. 验收口径与首轮目标

### 12.1 计时定义

- tapToVisible：用户激活意图提交到目标内容的首个可见帧。
- swipeToVisible：滑动切换提交到新内容首个可见帧；另记从目标页首次显露到可见帧，以及切换过程最大黑屏/旧帧冻结时长，防止靠延迟提交“优化”数字。
- seekToVisible：松手提交最终目标到目标容差内帧可见；seekToPlaying 另记从提交到目标画面持续推进且满足音频同步。
- warmHit：按 L1/L2/L3 分层；不把封面命中或 initialize 完成算 L3。
- stallRatio：稳定播放开始后的卡顿时长 / 实际观看时长；首播和主动 seek 单独统计。
- traffic：总下载、实际消费、推测预取、未消费预取、重复下载分别记录。

首帧成功后至少继续观察 2 秒目标画面推进与音频状态，避免“仅闪出一帧就卡住”被记录为成功。时间使用单调时钟，跨 Dart/native 对齐时钟偏移，不把两个时钟直接相减。

### 12.2 候选性能目标

前提：720p H.264、约 1.5–2.5Mbps、GOP 1–2 秒，标准机型；Wi-Fi ≥20Mbps/RTT≤50ms 或移动网 ≥10Mbps/RTT≤100ms；预载条件满足时按等级分组。下列全部为待验证设计目标。

| 场景 | P50 目标 | P95 目标 | 分组说明 |
| --- | --- | --- | --- |
| L3 命中，相邻滑动 | ≤80ms | ≤150ms | 仍需计入最终 Surface 接管成本 |
| L2 命中，相邻滑动 | ≤200ms | ≤400ms | 仍有准备/解码开销 |
| 无客户端缓存、CDN 命中起播 | ≤500ms | ≤1000ms | 不代表所有运营商或回源情况 |
| 本地依赖齐全的最终准确 seek | ≤120ms | ≤250ms | 与目标误差一起验收 |
| 未缓存目标，正常网络 seek | ≤350ms | ≤800ms | 依赖码率、关键帧、CDN 与资源格式 |
| 弱网/冷回源/资源异常 | 先收基线 | 单独设分组目标 | 不承诺固定零等待 |

同时检查：所有目标项 ID 正确、无过期任务抢播、始终至多一路有声、无 codec 泄漏，预取收益对应的额外字节与功耗可接受。性能改进不能以明显降低画质或错误跳转时间为代价。

### 12.3 测试矩阵

| 维度 | 必测 |
| --- | --- |
| 平台与设备 | Android 低/中/高档、不同 codec 能力；iOS 较老与较新机型 |
| 内容 | 短/长视频，720p/1080p，高运动高峰值码率，MP4/HLS，长 GOP 与标准 GOP |
| 网络 | Wi-Fi/4G/5G，限速、延迟、丢包、切网、断网后恢复 |
| 地域 | 中国/新加坡按真实业务覆盖，CDN 命中与回源分别统计 |
| 操作 | 慢滑、快速连滑、反向、取消，连续 seek，seek 后立即换片，播放中切后台 |
| 生命周期 | 页面退出、前后台、锁屏/来电、音频焦点变化、低内存、代理失效 |
| 鉴权 | 签名即将过期、刷新成功/失败、401/403，跨账户缓存隔离 |
| 协议 | HEAD/200/206/416、开放/尾部 Range、长度未知、服务器不支持 Range、版本变更 |
| 稳定性 | 连续数百次切换及至少 15 分钟持续滑动，观察资源是否达到稳定平台 |

每个主要“设备×网络×缓存等级”桶建议采集至少数百次事件，再比较 P50/P95；失败、取消、超时单列，不能从样本中删除后只报成功请求。以 release/profile 和真实设备为主，debug 与模拟器结果不作为最终性能验收。

## 13. 按优先级实施

| 阶段 | 交付物 | 通过条件 |
| --- | --- | --- |
| P0 基线与稳定性 | 已验证的错误恢复/销毁保护；真实首帧和 seek 事件；两类七牛样本检查 | 不漏报错误、不串片；能够解释当前耗时来自哪一段 |
| P1 媒体/CDN 规范 | faststart、GOP 对照、HLS 2/4 秒样本、Range/缓存键检查 | 同资源可复测，版本/签名更新不混缓存 |
| P2 引擎骨架与 L2 Feed | 统一意图、会话、资源身份、预算、取消；当前+下一条窗口 | 快滑不堆任务，预取确实被播放消费 |
| P3 Android L3 验证 | Media3 共享预载/播放器、帧事件、双槽接管 | 在目标设备上达到分层首帧目标，codec/音频释放正确 |
| P4 iOS L3 验证 | AVPlayerItem/preroll/输出就绪；MP4/HLS 分格式缓存验证 | 不将 preroll 当可见首帧，切换和后台恢复稳定 |
| P5 Seek 完整优化 | 关键帧/分片定位、目标优先加载、最后目标生效 | 快速拖动正确，准确模式时间误差满足约定 |
| P6 自适应与灰度 | 网络/设备降级、成本报表、远程开关、自动回退 | 画质、内存、流量、功耗与 QoE 同时达标 |

P1 与 P2 可在项目组织上并行，但不跳过共同的 P0 测量口径。Android/iOS 都是正式支持目标；将 Android 原型先跑通仅为降低一次验证的变量，不代表延后定义 iOS 的接口。

不预先承诺固定人天：需要先明确 A/B 页面代码、真实视频格式、样本与机型范围。第一轮技术关口是“真实样本下，数据预热是否复用、第二会话能否有效准备、Surface 接管是否产生额外等待”。这些结果决定缓存和插件扩展深度。

## 14. 下一步需要补齐的输入

1. 每种主格式至少两条可测试资源：短视频与较长视频，连同签名有效期/鉴权方式；不要在公开报告中放生产密钥。
2. 现有 A/B 滑动页面及控制器持有方式，以确认预载是否已存在、是否重复下载。
3. 目标平台、主要设备、常见码率/时长及播放区域。
4. CDN 的 Range、缓存参数策略和媒体处理配置的当前值。

有了这些输入后，先产出基线报告和原型验收结果，再把本方案中的实验值收敛为可执行配置。

## 官方参考

以下来源用于核实平台能力和协议约束；调度规则、预算、性能目标及模块边界为本方案的工程建议。

- [S1 Media3 首帧事件](https://developer.android.com/reference/androidx/media3/exoplayer/analytics/AnalyticsListener#onRenderedFirstFrame(androidx.media3.exoplayer.analytics.AnalyticsListener.EventTime,java.lang.Object,long))
- [S2 Media3 帧元数据](https://developer.android.com/reference/androidx/media3/exoplayer/video/VideoFrameMetadataListener)
- [S3 Apple AVPlayerLayer.isReadyForDisplay](https://developer.apple.com/documentation/avfoundation/avplayerlayer/isreadyfordisplay)
- [S4 Apple AVPlayer.preroll](https://developer.apple.com/documentation/avfoundation/avplayer/preroll(atrate:completionhandler:))
- [S5 Apple seek 容差](https://developer.apple.com/documentation/avfoundation/avplayer/seek(to:tolerancebefore:toleranceafter:completionhandler:))
- [S6 Media3 预加载与播放接管](https://developer.android.com/media/media3/exoplayer/preloading-media/preloadmanager/manage-play)
- [S7 Apple AVAssetResourceLoaderDelegate](https://developer.apple.com/documentation/avfoundation/avassetresourceloaderdelegate)
- [S8 RFC 9110 HTTP 语义](https://www.rfc-editor.org/rfc/rfc9110.html)
- [S9 七牛视频加载慢及 moov 排查](https://developer.qiniu.com/fusion/3883/download-problem-faq)
- [S10 七牛 HLS 切片参数](https://developer.qiniu.com/dora/1485/audio-and-video-slice)
- [S11 七牛 CDN 域名配置与 Range 回源](https://developer.qiniu.com/fusion/13364/fusion-api-domain-config)
- [S12 七牛 CDN 缓存键配置](https://developer.qiniu.com/fusion/4944/cache-configuration)
- [S13 七牛 CDN 缓存预取](https://developer.qiniu.com/fusion/13367/fusion-api-cache-management)
