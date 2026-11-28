# Brighton 播放引擎方案 v1.1 · MP4 优先复核版

日期：2026-11-28。适用工程：brighton_video_player。状态：多智能体复核修订稿；参数与性能目标待真实七牛 MP4 及真机基线验证。

本文面向 Flutter Android/iOS 点播：七牛对象存储 + CDN、相邻视频滑动切换、进度拖动快速恢复。用户已确认当前以 MP4 为主，未来再支持 HLS/m3u8 及其他格式。首期围绕普通渐进式 MP4 完成性能闭环；HLS 是后续适配目标，不作为 MP4 交付的依赖。Web/桌面通过独立后端扩展。

本版相较 v1.0 明确了 MP4 主线、资源键与区间分离、L2/L3 两种接管路径、Seek 与加载并行推进、原生与格式适配边界，以及全量操作的验收分母。

## 1. 建议采用的总体路线

建设“播放调度引擎 + 原生播放后端 + 统一资源缓存 + 云端媒体规范”。Flutter 保留界面与手势；纯 Dart 内核负责意图、预算、会话和策略；Android 使用 Media3/ExoPlayer，iOS 使用 AVFoundation，补齐预载接管、首帧事件、目标位置预取和缓存控制。

现有 brighton_video_player 继续作为 UI 与兼容入口。先接入适配器，再逐步下沉性能关键路径，保留旧实现作为灰度对照及回退路线。引擎不自行实现视频编解码器。

“无感”应定义为：目标视频的真实内容已经准备好，滑动时及时显示并继续推进，音频归属正确、无黑屏和错帧。仅用封面或上一条画面遮挡等待，不能算播放成功。

命名约定：业务里的视频 A、视频 B 是相邻内容；参考图中的 A 段、B 段是数据预热与解码预热。本文使用 L0–L3 表示准备程度，避免混淆。

### 尚未确认的业务条件

- MP4 的通常时长、分辨率、峰值码率、实际 GOP、moov 位置与音视频交织方式；是否包含 fragmented MP4。
- 主要播放区域、运营商和目标机型；是否包含直播、DRM、付费离线内容。
- 业务现有 A/B 滑动页面的实现。本次检查的组件仓库没有该页面或参考图中的 stream_kernel。
- 七牛 CDN 域名、鉴权、缓存键、Range 回源的实际配置；当前没有读取账户设置或测量真实资源。

当前基线按 Android/iOS、普通渐进式 MP4 点播、同屏仅一个有声视频设计。fMP4、HLS、其他容器、直播与 DRM 分别走后续能力验证。以下阈值是首轮实验值，不是已测成绩。

## 2. 两张参考图的取舍

| 参考设计 | 结论 | 本工程的落地方式 |
| --- | --- | --- |
| PlaybackEngine + EngineConfig 统一门面 | 采用 | 业务只提交播放意图、相邻列表和位置，配置集中管理 |
| 纯 Dart 决策、配置、生命周期、诊断 | 采用边界 | 策略可纯 Dart 单测；解码器、Surface、播放器与 I/O 在平台适配器后面 |
| 先元数据/清单，再媒体预取，再解码 | 采用 | L0–L3 分级就绪，不能把下载成功等同于可显示 |
| 在途合并、TTL、任务代次 | 采用 | 资源级去重 + 会话/跳转代次 + 订阅者引用计数 |
| 预载槽 matches → take → play | 分级采用 | L3 复用已准备原生会话；L2 只复用数据/媒体源，仍可能需要 prepare |
| 单预载槽 | 调整 | 默认一个当前会话 + 一个下一条预载会话；上一条保留数据，低端机降级为单解码器 |
| onTapDown 触发，onTapCancel 取消 | 扩展 | 同时接入滑动方向、速度、可见比例、停留时间；取消自己的订阅，不能误杀共享请求 |
| 固定 5 分钟 TTL | 调整 | URL 有效期、内容版本、权限租约与媒体字节寿命分开管理；不能把签名过期直接当作字节缓存过期 |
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
| FormatAdapter | MP4/HLS 等资源计划、依赖语义与能力协商；调用后端解析能力 | 在 Dart 重写所有容器解析器，或承诺所有格式同等支持 |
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

### 3.1 为未来格式预留的边界

“格式”至少要分为传输方式、容器、编码和加密四个维度。MP4 是容器，HLS 是流式传输方案，m3u8 通常是 HLS 清单；三者不能塞进仅凭文件后缀判定的同一个枚举。[S14]

MediaDescriptor 包含 contentId、assetVersion、delivery（progressive/hls/dash/其他）、container、MIME/codec hints、encryption、时间轴类型、授权范围、候选码流和可更新请求凭证。以服务端可信描述为先，必要时由后端结合响应信息/内容探测确认，不能只判断 URL 是否以 .mp4 或 .m3u8 结尾。

时长、宽高和码率可按现有数据渐进补齐；最低激活条件是可识别的资源、可访问请求与有效授权。缺少非必要详情时，不增加串行业务请求阻塞起播。

FormatAdapter 输出 SourcePlan，表达资源/子资源身份、依赖、可寻址方式与可选位置提示；PlayerBackend 持有真正的 MediaSource/AVPlayerItem/输出资源。纯 Dart 不持有原生对象，不强制各后端返回无法提供的完整时间到字节索引。

| 格式路线 | 寻址/缓存语义 | 实施范围 |
| --- | --- | --- |
| 普通 MP4 点播 | 同一媒体对象 + 多个字节区间；原生解析/定位优先 | 首期完整实现与验收 |
| 独立 fMP4 | 初始化信息、fragment 索引与随机访问能力须单测 | 发现真实样本后独立启用，不能直接套普通 MP4 索引假设 |
| HLS VOD | 清单、variant、init、音视频分片、密钥等依赖图 | 后续实现 HlsAdapter；继续复用会话与预算层 |
| DASH 或其他流协议 | MPD/其他描述与分段依赖 | 按实际业务实现相应适配器，不在首期建设完整支持 |
| WebM/MKV 等容器 | 原生后端及设备 codec 能力决定可播/可 Seek 性 | 探测后协商，不支持则服务端提供兼容转码或明确失败 |
| 直播/DRM | 滚动可寻址窗口、授权/密钥/许可证生命周期 | 单独项目范围，不复用任意点播缓存权限假设 |

为每种资源协商 playable、seekable、seekWindow、dataWarmup、outputWarmup、cacheMode 和 frameEvidence。MP4 首期能力缺失应触发明确降级；增加未来格式时不修改 FeedCoordinator 的滑动意图语义。

首期保持 MP4 优化路径直接、可测；只保留必要接口，不预建完整 HLS 清单重写、DRM、全格式解析和复杂自动换内核系统。

## 4. 资源就绪等级与可见首帧

| 等级 | 完成内容 | 是否占解码器 | 允许宣称 |
| --- | --- | --- | --- |
| L0 描述就绪 | contentId、版本、可访问地址与授权；时长/候选码流按已有信息提供 | 否 | 已获得必要播放信息 |
| L1 索引就绪 | MP4 索引，或 HLS 清单/目标分片与初始化依赖 | 否 | 能定位起播点 |
| L2 数据就绪 | 目标位置最小解码依赖及必要音频/初始化依赖可用；后续缓冲渐进补齐 | 否或仅源准备 | 已减少网络等待，仍可能需要 prepare/解码 |
| L3 输出就绪 | 对目标会话/码流/时间的解码输出已准备，输出目标可接管 | 是 | 可进行低延迟会话接管 |
| Visible 目标画面可见 | 当前业务项的目标帧已呈现；持续推进另按有效播放意图验收 | 是 | 计入对应证据等级的目标首帧，支持暂停时目标静帧 |

Media3 DefaultPreloadManager 的源准备、轨道选择、编码样本加载属于 L1/L2，不是 L3。L3 需要另有已准备的 standby player 与输出，或经过验证的解码器预热能力；两者均计入 native 资源预算。L2 的官方激活流程仍可包含 setMediaSource + prepare，不能宣称“预加载完成后完全不需要 prepare”。[S6][S15]

Android 的 onRenderedFirstFrame 对 Surface/流切换后的首帧有用；尺寸、STATE_READY、prepare 完成均不是等价信号。该回调不保证每次普通 seek 都重新触发，seek 需补目标 PTS 的帧级证据。[S1][S2]

iOS 使用 AVPlayerLayer 时可观察 isReadyForDisplay；preroll 是管线预备，要求播放器处于适当状态，并不能单独证明 Flutter 已经显示了新画面。[S3][S4]

首帧证据分为 decoded、outputSubmitted、visibleEstimated、visibleVerified。原生帧提交与 Flutter 帧时序组合只能形成可见估计，不能当作操作系统已经实际显示该帧的严格回执。测试使用内嵌 contentId/PTS 的素材，并用真机外部录像/高速摄像校准。证据不足时只上报可证明等级，不对外宣称 visibleVerified。

Flutter Texture 路线按其实际 pixel buffer/纹理提交能力上报；AVPlayerLayer 的 isReadyForDisplay 不能直接套用到所有渲染路线。Android 的 frame-about-to-render 同样是输出前事件，需要标记其证据等级。

就绪不是永久或单调状态。区间淘汰、版本/码流改变、授权失效、player 回收都会使对应就绪证据失效；Surface 重建则使 outputReady 失效但不必使 playerReady 失效。就绪证据附带资源版本、目标时间窗口、会话/输出代次，激活时复核。

优先由会话持有稳定纹理/输出资源，UI 只绑定渲染租约。Android 使用 SurfaceProducer 时处理 onSurfaceCleanup/onSurfaceAvailable：递增 surfaceGeneration，停止使用失效 Surface，新输出可用后重新确认目标帧。[S18]

首帧事件必须携带 mediaId、sessionId、operationId、surfaceGeneration、证据等级，以及能取得的 PTS；不能要求没有 PTS 的原生回调凭空提供 PTS。准确目标帧测量需要后端补充能关联目标时间的证据。预载槽中早已产生的回调，不得误算成用户滑入后的可见首帧。

## 5. 滑动切换：当前会话 + 下一条预载

### 5.1 默认持有规则

| 内容相对位置 | 默认策略 |
| --- | --- |
| 当前 i | 唯一有声、最高带宽优先级、Surface 保持稳定 |
| 下一条 i+1 | 稳定方向后升到 L2；设备允许、预算充足时升 L3 |
| 上一条 i-1 | 暂停并短时保留索引/数据；反向滑动时提高优先级 |
| 下下条 i+2 | 仅 L0/L1 或少量受预算限制的预取 |
| 更远项目 | 元数据候选，不创建原生播放器 |

默认最多两个视频会话，但两个 player 不等于恰好两个 codec；音轨、renderer prewarming 与 fallback 都可能增占资源。预算统计实际视频/音频 decoder、样本缓冲和 Surface/纹理。发生 codec 不足、内存压力、发热或掉帧时，下一条退为 L2，当前播放优先。低端单解码器路线单独验收，不套用双槽的延迟目标。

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
4. **L3 命中**：复用原生 player/item 与输出租约，验证可接管后移交所有权。**L2 命中**：接管预载数据/MediaSource，由当前播放后端执行必要的 prepare；不能承诺两种路径都无须初始化。
5. 将 B 绑定到最终可见输出。若替换 Surface 导致重新输出，需要重新确认可见帧，不能假设离屏帧永远可直接搬运。
6. 按会话代次原子移交音频租约：B 保持静音/无焦点直到激活条件满足，A 先撤销声音输出，B 再获取播放音频所有权。记录短暂音频空隙和音画偏差，不能用长期静音掩盖卡顿。B 的目标可见帧确认后完成画面移交。
7. 回收 A 的解码资源或将其转为可回看的轻缓存，然后预热 C。

低级别命中时逐级补齐准备；完全未命中则走冷启动。所有路径共用一个状态机，不能演变成互不一致的两套播放器。

## 6. 进度拖动：围绕目标关键帧调度

### 6.1 区分预览与真正跳转

拖动过程中，时间标签与缩略图立即更新；可选低频预览，但不每移动一个像素就执行精确 seek。缩略图使用独立故事板/低成本图片资源，不额外启动完整视频解码会话。

手指松开时，立即提交最终目标，去掉现有 200ms + 50ms + 轮询的固定等待。任何限频发生在拖动预览阶段，不能无条件追加到最终提交之后。

### 6.2 一次最终 seek

1. 递增 seekGeneration，保存用户之前的播放/暂停意图；此前的回调失去状态提交权。
2. 暂停下一条预热/完整后台下载，将目标依赖提升为最高优先级。
3. MP4 首期由 Media3/AVFoundation 解析器定位 sample/keyframe 与实际读取范围；有可验证的索引提示时再主动预取。不得使用文件大小 × 时间比例估算 VBR 位置。未来 HLS 改用真实清单时间轴及子资源依赖。
4. **立即向后端提交最终 seek，并与目标缺口加载协同推进**。当前所需的最小解码依赖先到先消费；目标后约 2–4 秒只是渐进补齐预算，不能等它全部下载完才执行 seek/显示画面。
5. 有能力的平台取消旧原生 seek，否则串行并仅保留最后目标，避免队列无限增长。播放器真实读取、主动预取和已有任务共用缓存/在途合并，不另建重复下载链路。
6. 验证目标时间附近的实际解码输出与当前代次。回调完成、播放时间变量变化和帧真正出现分别打点。
7. 按完成时仍有效的最新用户播放意图恢复；没有新意图时才沿用 seek 前状态。等待期间用户点了暂停就保持暂停，不得由过时任务强制 play。
8. 当前可连续播放预算恢复后，再恢复相邻视频预取。

### 6.3 快速定位与准确定位

提供 FastPreview 和 Accurate 两种模式。快速预览可接受相邻同步帧；最终松手默认采用准确模式，必要时从前一个关键帧解码到目标帧。产品若允许落在附近关键帧，需要明确展示与验收误差，不能偷偷将 63 秒请求改成 60 秒播放。

iOS 的 seek tolerance 可以交换速度与精度；零容差可能增加解码耗时。该选择通过后端能力与配置表达，不硬编码成所有场景都零容差。[S5]

准确模式以呈现时间轴上的目标帧/帧区间校验：先将越界目标归一化，再定位覆盖目标时刻的可呈现帧。常规 30/60fps 样本的首轮容差候选为 50ms，并记录首次显示 PTS 与目标误差；可变帧率按实际相邻 PTS/帧持续区间验证，不能套同一固定误差。快速模式的关键帧落点成绩必须单列。

iOS 新目标可使用 cancelPendingSeeks 取消旧跳转；旧 completion 的 finished=false 属于取消结果，不算故障，也不得触发旧任务 play。preroll 之前确认 ready、rate=0 并对齐目标位置，位置/速率改变会使准备结果失效。[S4][S19]

缓存管理的 30 秒桶不能决定实际 seek 起点。对长 GOP 文件，客户端缓存再快也仍需解码依赖帧，应首先优化媒体产物。

## 7. 缓存、下载与本地代理

### 7.1 一个资源加载入口

播放器实际读取与预取必须使用同一份可复用数据，或能够可靠移交同一个 MediaSource/AVPlayerItem。禁止“Dart 先下载一份、原生播放器又用另一个 URL 独立再下载一份”的伪预加载。

Android 优先使用共享的 Media3 加载器、数据源与缓存。DefaultPreloadManager 和播放器应由同一个 Builder 构造，并在激活时取出预载 MediaSource；不能为每个列表项分别创建互不共享的加载栈。[S6]

iOS 采用分格式策略：MP4 可实验 AVAssetResourceLoaderDelegate + 原生共享加载器/区间缓存；HLS 先依靠 AVFoundation 自身准备和 preroll 获得收益。ResourceLoader 不等同于能够无改造透明拦截所有原生 HTTP/HLS 子请求。[S7]

如需跨会话精确复用 HLS 分片，再评估经过协议验证的本地代理或专门缓存后端。不能把离线 HLS 下载能力直接等同于实时预取可无缝共享。iOS HLS 的缓存接入作为独立技术验证关口。

### 7.2 缓存身份与一致性

缓存必须分为两层：

- ResourceKey：tenant/permissionScope + contentId + assetVersion + rendition/实际字节表示 + resourceKind + 必要变换参数。它标识一个完整资源，不包含本次请求的 offset/length。
- CacheSpan：ResourceKey 下的 [offset, offset + length) 已验证区间；下载合并、缺口查询和 pin 在此层操作。Media3 CacheKeyFactory 对同一资源的不同请求区间必须返回同一个键。[S16]

MP4 文件内音视频共用同一份容器字节时，选择不同音轨不凭空生成另一份文件缓存；音轨选择进入会话/预载匹配条件。HLS 独立音频文件或实际转码表示不同才分成独立 ResourceKey；分片是各自资源，分片内 BYTERANGE 再用 CacheSpan 表达。

- 请求 URL、内容版本、授权租约与缓存字节寿命分离。签名失效时获取新地址；已验证且仍获授权的同版本媒体字节可复用。字节不能因账号权限失效而继续对未授权会话开放。
- 不统一删除所有 query 参数；影响转码、清晰度、内容版本的参数必须进入身份。
- 优先用不可变版本路径。区间合并需同一对象版本和一致字节表示；按 HTTP 验证语义处理 ETag/If-Range，弱 ETag 不作为强区间一致性证明。版本变更时废弃旧区间，不拼接新旧数据。
- HLS init、音视频片段、加密相关数据分别识别；受保护密钥的缓存遵循授权策略。
- .tmp 写入完成、校验长度/版本后再原子发布；崩溃后的半文件不算命中。
- 以“字节/区间/时间窗口可用”表达状态，不用 cacheSegments=9999 代替实际完整性。

### 7.2.1 MP4 读取与缓存的首期契约

1. 起播优先消费 native 解析器实际需要的索引和媒体数据，不固定下载“前 2MB 就算就绪”。moov 可能较大或在尾部，不能用固定头/尾长度代替真实解析结果。
2. Android 让原生 extractor 与共享数据源驱动缺口读取；iOS ResourceLoader 根据 loading request 的 currentOffset/length 增量供数。没有完整满足请求时不能提前 finishLoading，否则可能被底层视为文件截断。[S17]
3. 有可验证的原生索引接口或服务端 sidecar 时，才增加时间到字节的预测优化；首期不要求纯 Dart 重写 stbl/elst、音视频交织、B 帧时间轴和 fMP4 索引。
4. 收到 206 时校验 Content-Range 的起止和总长、实际体长度与版本。服务器对 Range 返回完整 200 时，按从 0 开始的完整表示处理，不把它写到所请求的非零偏移；探测不支持范围读取后降级并单独统计。
5. Content-Encoding 会改变区间所对应的字节表示。媒体范围传输保持一致，必要时请求 identity；缓存偏移以实际验证的表示为准，不能把透明解压后的字节按原偏移混写。
6. 缓存读取出现损坏/校验失败时隔离对应区间再补拉，连续失败在有界重试后回退到原 CDN 直连。不能因关闭缓存使同一失败会话反复从 0 重开。

### 7.2.2 元数据探测预算与异常响应

冷启动允许有限探测：缓存尚无元信息时可使用后端加载、可用的 HEAD，或服务端不支持 HEAD 时的小范围 GET。探测结果与对象版本绑定。热切换不得重新串行执行 HEAD、完整磁盘扫描和完整索引解析。索引探测与媒体预取采用独立预算；大 moov 或未知结构超预算后由后端正常加载、下调就绪等级，不伪报完成。

| 上游结果 | 资源通道处理 |
| --- | --- |
| 206 且范围/长度/表示一致 | 写入该 ResourceKey 的已验证 CacheSpan，合并相邻可用区间 |
| 对非零范围返回完整 200 | 按完整表示起点 0 处理；检查是忽略 Range 还是版本变化，禁止错位写入 |
| 416 | 结合已验证长度/版本区分真正越界与过时元数据；允许一次重探，避免无限重试 |
| 弱/不一致验证信息、范围不匹配、短响应 | 拒绝错误拼接，隔离问题区间，按有界策略重探/补拉/直连降级 |

上述处理遵循 HTTP 范围与条件请求语义。[S8]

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

内存预算计算包含应用堆、编码媒体缓冲、native 解码器、输出帧队列和 GPU 纹理。不能仅凭 Dart heap 很小就认定引擎低内存。上述时间/容量值是策略目标；各平台有些配置仅是偏好而非硬上限，必须报告实际观测值。

### 7.4 请求优先级与取消

P0：当前缺口、最终 seek、必要签名/初始化依赖；P1：当前前向连续缓冲；P2：下一条 L2/L3；P3：更远候选、故事板、显式离线下载的低优先阶段。

相同资源请求在途合并。两个订阅者共用一段下载时，取消一个仅解除它自己的租约；最后一个订阅者退出后，才能取消底层网络任务。超时包裹不等于传输取消，必须将 cancel token 传播到网络层。

去重与缓存写锁必须支持优先级继承：当前播放请求命中一个在途后台任务时，提升该任务优先级；长范围任务拆成有界块，取消及时释放连接与区间锁，已完成区间先读先用。高优先级请求等待超过配置预算时允许有界旁路补拉并记录重复成本，不能为追求零重复而无限等待后台锁。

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

当前只要求 MP4 产物与原资源/标准化资源对照：先验证 faststart、实际 GOP、峰值码率、音视频交织和 Range。HLS 参数作为后续参考，首期无需把全量资源另做 HLS。未来有自适应需求时，再以同内容、相近画质和相同设备/网络比较两条格式路线。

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

全引擎只有一个 active audio lease。B 的 volume=0 不等于没有申请音频焦点；Android 预载明确禁止自行争抢焦点，iOS 由 App 级音频协调器统一管理音频会话。切换中用户暂停、来电、后台、耳机事件也必须保持最终用户意图。

音频移交是可回滚事务：获取原生 A 停止输出确认后才放行 B；B 失败时，仅在 A 租约仍有效且用户仍希望播放的条件下恢复 A。取消/换片后旧 completion 不得回滚到错误项目。记录 A 停音、B 新帧、B 起音时点，检查双声、旧声残留及新画面无声间隔。无音轨/用户静音/暂停另分组，不拿静音规避音画验证。

释放时先撤销租约/推进代次，再解绑 UI/Surface、取消专属任务、归还共享资源、释放 decoder。dispose 必须幂等；原生异步完成后发现代次失效，释放自己的产物，不写入新会话。

### 9.1 原生后端执行边界

Android 将 player 控制与观察派发到指定 application looper，preload/playback 线程和 MediaSource 交接遵循锁定的 Media3 版本契约。iOS 在受控执行上下文协调 player/item、观察者与 completion，网络/磁盘使用受限队列；Dart 侧串行不自动消除 native 竞争。

Media3 的“共享构建基础”不表示所有可变对象都复用同一实例。BandwidthMeter、LoadControl、媒体源工厂按版本配置，TrackSelector 通过相同实现/配置的工厂创建适当实例；滑窗移出时 remove，退出按依赖关系释放 manager/player。[S20]

## 10. 对外接口与目录建议

以下是接口设计草图，不是已经可运行的 SDK：

```dart
abstract interface class PlaybackEngine {
  Stream<EngineEvent> get events;
  PlaybackOperation<PlaybackLease> activate(PlaybackIntent intent);
  WarmLease warm(PlaybackIntent intent, WarmLevel level);
  void updateFeed(FeedWindow window);
  PlaybackOperation<SeekResult> seek(PlaybackLease lease, SeekIntent intent);
  Future<void> deactivate(PlaybackLease lease);
  Future<void> updateConfig(EngineConfig config);
  Future<void> dispose();
}
```

activate/seek 同步返回操作句柄，包含 operationId、立即可用的 cancel()、状态流和结果 Future。调用者无需等异步激活返回租约就能取消；后台准备即使完成，失效操作也无权抢占输出。结果终态区分成功、失败、超时、被新意图替代、用户取消。

PlaybackLease 的 SessionControl 接受 play/pause、用户播放意图、倍速/音轨等控制，并参与意图版本校验；Flutter 桥接层负责 Surface/Texture 绑定，不把 Widget 传入纯 Dart 包。可见首帧由事件及证据等级单独表达。warm 返回独立可升级/取消租约，暴露真实准备等级。

| 建议位置 | 内容 |
| --- | --- |
| packages/playback_engine/lib/ | 纯 Dart：意图、会话状态、调度、预算、事件模型 |
| packages/playback_engine/test/ | 可控时钟/网络/播放器模型下的状态与取消测试 |
| packages/playback_backend_flutter/ | Flutter 桥接、后端能力声明、纹理/视图绑定 |
| packages/playback_backend_flutter/android/ | Media3 适配、共享加载、预载与输出事件 |
| packages/playback_backend_flutter/ios/ | AVFoundation 适配、preroll、分格式加载验证 |
| lib/src/ | 原组件兼容门面、控制器、UI delegate |
| example/lib/ | 单视频、Feed、Seek 压测与诊断页面 |

首期以 PlaybackEngine、SessionPool、ResourceLoader/Store、PlayerBackend 四个实质边界为主；Feed/Warm/Seek 先作为内部策略，FormatAdapter 保持薄接口。在内部目录验证后再按复用价值拆包，不同时重排全部目录和替换全部后端。

配置采用不可变快照和版本号。支持按平台/机型/网络远程覆盖，安全应用到新任务；缓存路径、后端种类、原生池大小等结构性配置在安全边界重建，不能播放中任意热改。

能力根据设备、后端版本、delivery/container/codec、保护方式和渲染模式共同协商。frameEvidence 使用枚举等级而非一个真/假标记；资源能力不适用时明确报告 unavailable。当前没有完成原生原型，下面各项均为待验证，不因方案列出就视为已经支持。

| 首期 MP4 能力 | Android 状态/降级 | iOS 状态/降级 |
| --- | --- | --- |
| L2 数据预热及实际消费 | 待验证共享 MediaSource/缓存；失败回普通加载 | 待验证 Item/ResourceLoader 复用；失败回原生普通加载 |
| L3 解码与输出准备 | 待验证 standby player；资源不足降 L2 | 待验证 Item/preroll/输出链路；证据不足降级 |
| 稳定渲染租约与输出重建 | 待验证 SurfaceProducer/渲染模式 | 待验证 Texture 或 Layer 路线 |
| 准确目标帧证据 | 待验证 PTS 关联 + 输出估计/外部验证 | 待验证目标 buffer/Layer 证据 + 外部验证 |
| 旧 seek 取消 | 按锁定后端版本能力验证；否则最新目标串行 | 待验证 cancelPendingSeeks 的代次与回调处理 |
| 音频租约确认/回滚 | 待验证焦点、停止输出与播放意图 | 待验证 App 音频协调与播放意图 |
| 内存/codec 压力降级 | 待验证实际资源计数与回收 | 待验证实际内存/输出回收 |

缺失能力时降低实际就绪等级并纳入全量统计，不静默冒充支持。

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

迁移采用相同样本的旧路线、新调度、原生增强三组对照。固定资源版本、感知画质、Feed/Seek 脚本和客户端缓存状态；CDN 命中状态另记，交叉/随机调整运行次序，控制设备温度与连接热身，避免后测组天然占便宜。

灰度按客户端版本、平台/机型、资源格式、实验组固定分配；可独立关闭 L3、推测预取和新后端。压力/错误越界先降 L3，再降预取，必要时在会话边界回已验证后端，不能播放中不断来回换内核。当前会话要降级时保留目标内容、进度和用户意图，按明确恢复事务处理。

错片、过期任务抢播和双音频属于停止放量的正确性问题；错误率、卡顿、内存峰值/增长斜率、功耗与额外流量的数值门槛，在 P0 基线后按设备档位冻结。成本门槛未定或无法观测时不声称已经具备放量依据。UI 重做与引擎性能改造分别验收。

## 12. 验收口径与首轮目标

### 12.1 计时定义

- tapToVisible：用户激活意图提交到目标内容的首个可见帧。
- swipeToVisible：滑动切换提交到新内容首个可见帧；另记从目标页首次显露到可见帧，以及切换过程最大黑屏/旧帧冻结时长，防止靠延迟提交“优化”数字。
- seekToVisible：松手提交最终目标到目标容差内帧可见；seekToPlaying 另记从提交到目标画面持续推进且满足音频同步。
- warmHit：按 L1/L2/L3 分层；不把封面命中或 initialize 完成算 L3。另报提交时 L2/L3 就绪覆盖率，不能只选命中请求算耗时。
- stallRatio：播放意图有效期间的非主动卡顿时长 /（正常播放推进时长 + 非主动卡顿时长）；排除主动暂停/后台，首播和主动 seek 单列，并报告各自耗时及次数。
- traffic：总下载、实际消费、推测预取、未消费预取、重复下载分别记录。

每个提交意图有唯一终态：成功、失败、超时、被新意图替代、用户取消；全部保留。播放意图仍有效时，首帧后继续观察最多 2 秒或直到结尾/意图结束，避免仅闪一帧后卡住被算稳定成功。暂停 seek 验证目标静帧和保持暂停；短视频、结尾 seek、快速连滑分别按可观察窗口判定，不能统一要求推进满 2 秒。

时间使用单调时钟，跨 Dart/native 对齐时钟偏移。证据等级随样本记录，不能把 outputSubmitted 的耗时包装成光学验证的可见耗时。

### 12.1.1 必须同时报告的全量指标

| 指标 | 分子 / 分母 |
| --- | --- |
| L3 就绪覆盖率 | 提交时 L3 合法就绪次数 / 全部有效切换提交次数 |
| L2 及以上覆盖率 | 提交时至少 L2 合法就绪次数 / 全部有效切换提交次数 |
| 预载接管成功率 | 实际接管预载会话次数 / 尝试接管预载会话次数 |
| 全量切换达成率 F(t) | 提交后 t 内正确显示目标内容次数 / 全部有效切换提交次数 |
| 预取消费率 | 观察窗口内被真实播放读取的预取唯一字节 / 推测预取唯一字节 |
| 非必要重复下载率 | 同一版本/表示/区间的非必要重复网络字节 / 总网络字节 |

提交在手势/业务确认时打点，不能为等预载就绪而延迟提交事件。F(t) 可按 150/400/1000ms 等窗口报告，同时报所有意图终态数量及各自比例；新意图替代/用户取消不悄悄从全量分母删除。另可报告有足够观察时间的操作分组，但必须标清条件。

成功样本延迟的 P50/P95 与 F(t)、失败/超时分布一起展示；不能让失败被剔除后的 P95 冒充全量体验。预取消费窗口在测试前固定（首轮候选为当前 Feed 会话内且不超过 5 分钟）；同一字节反复读取只计一次，实际网络字节与资源唯一字节分别列出。

### 12.2 候选性能目标

前提：720p H.264、约 1.5–2.5Mbps、GOP 1–2 秒，标准机型；Wi-Fi ≥20Mbps/RTT≤50ms 或移动网 ≥10Mbps/RTT≤100ms；预载条件满足且输出代次仍有效时按等级分组。下列是成功且匹配分组条件样本的候选延迟目标，必须同时看全量达成率与覆盖率，不代表全量操作已达到该水平。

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
| 内容 | 首期 MP4：短/长视频、VBR/峰值码率、短/长 GOP、前/后置或较大 moov、多音轨/编辑时间轴；fMP4 独立探测与降级 |
| 网络 | Wi-Fi/4G/5G，限速、延迟、丢包、切网、断网后恢复 |
| 地域 | 中国/新加坡按真实业务覆盖，CDN 命中与回源分别统计 |
| 操作 | 慢滑、快速连滑、反向、取消，连续 seek，seek 后立即换片，播放中切后台 |
| 生命周期 | 页面退出、前后台、锁屏/来电、音频焦点变化、低内存、代理失效 |
| 鉴权 | 签名即将过期、刷新成功/失败、401/403，跨账户缓存隔离 |
| 协议 | HEAD 不可用、206 范围/长度错误、Range 被忽略返回 200、416、开放/尾部范围、表示变化、同路径版本替换、写锁优先级反转 |
| 稳定性 | 连续数百次切换及至少 15 分钟持续滑动，观察资源是否达到稳定平台 |

首轮集中 MP4、核心目标机型、正常/受限网络和各缓存等级，不进行所有维度的笛卡尔积。核心桶建议至少数百次事件，报告样本量与波动；失败、取消、超时单列，不能删掉后只报成功。HLS/其他格式未来专项加入。使用 release/profile 真机与受控素材验证，debug/模拟器不作最终性能验收。

## 13. 按优先级实施

| 阶段 | 交付物 | 通过条件 |
| --- | --- | --- |
| P0 MP4 基线与稳定性 | 错误恢复/销毁验证、首帧证据、最终 Seek 精度与计时、成本基线 | 不串片/不漏报；冻结各机型成本与灰度门槛 |
| P1 MP4 媒体/CDN 规范 | faststart、GOP 对照、真实 Range/响应校验、缓存键/版本 | 相同样本可复测；长 GOP 与尾置 moov 问题可解释 |
| P2 MP4 最小闭环 | 共享区间缓存 + 当前/下一条 L2 + Feed + 最终 Seek + 可取消操作/资源回收 | 预取被播放实际消费；滑动与准确拖动同批达标；无优先级反转 |
| P3 MP4 原生 L3 增强 | Android/iOS 分别验证 standby 会话、输出租约及音频事务 | 仅通过机型启用 L3；同时看全量覆盖率、收益和资源压力 |
| P4 MP4 自适应与灰度 | 预算、降级、成本报表、分层开关、会话边界回退 | 画质/精度/稳定性与成本同时满足已冻结门槛 |
| E1 HLS VOD 扩展 | HlsAdapter、清单/分片缓存语义、音轨/自适应/取消专项 | 不重写 Feed/会话控制面；完成相应平台能力验证 |
| E2 其他格式 | 按真实需求增加容器/协议能力协商及兼容输出 | 逐项声明支持范围，不将“可扩展”记为“已支持” |

P1 与 P2 的媒体检查/引擎骨架可在项目组织上并行，但先统一 P0 测量口径。MP4 最终 Seek 不等待双平台 L3 全部完成，L2 在低端设备也是正式可用路线。HLS 不阻塞首期 MP4 发布。

Android/iOS 都是正式目标，可按风险先做单平台原型，但接口从开始覆盖双平台能力差异。不预先承诺固定人天：第一轮技术关口是“真实 MP4 下数据是否复用、最终 Seek 是否正确且更快、第二会话/输出接管是否值得资源成本”。

## 14. 下一步需要补齐的输入

1. 首期至少两条真实 MP4：短视频与较长视频，连同签名有效期/鉴权方式；再增加 VBR、长 GOP、moov 后置等边界样本。未来 HLS 接入时另补清单/分片样本。
2. 现有 A/B 滑动页面及控制器持有方式，以确认预载是否已存在、是否重复下载。
3. 目标平台、主要设备、常见码率/时长及播放区域。
4. CDN 的 Range、缓存参数策略和媒体处理配置的当前值。

首期优先拿到 MP4 样本、A/B 页面和目标设备，就可以开始基线与 MP4 原型；无需等待未来 HLS 或其他格式的全部信息到齐。再将本方案的实验值收敛为可执行配置。

## 15. 多智能体复核记录

本版由四个独立复核方向审阅 v1.0，再由主审核对官方约束并合并修订。意见并非实测成绩；下面“已纳入”表示设计文字已修改，代码实现和真机验证仍待后续阶段。

架构与 QoE 两个方向已对 v1.1 做二次收口检查；最后提出的“暂停静帧不要求推进”和“Seek 完成遵守最新用户意图”两处歧义也已修正。

| 编号 | 级别 | 复核方向 | 问题与处置 | 状态 |
| --- | --- | --- | --- | --- |
| R01 | P0 | MP4 缓存/拖动 | ResourceKey 与 CacheSpan 分离，同一对象不同范围不生成不同 Media3 资源键 | 已纳入 7.2 |
| R02 | P0 | 原生/架构 | Media3 源/样本预取属于 L1/L2；L3 必须另有解码与有效输出 | 已纳入 4、5.3 |
| R03 | P0 | MP4/原生/架构 | 最终 Seek 与缺口加载协同；不等待目标后完整缓冲窗口 | 已纳入 6.2 |
| R04 | P0 | MP4 缓存/协议 | 处理 Range 被忽略返回 200、范围不匹配、旧长度和 416 | 已纳入 7.2.1/7.2.2 |
| R05 | P0 | 架构 | 激活 Future 返回前的取消空窗；改成立即可取消操作句柄 | 已纳入 10 |
| R06 | P0 | QoE/验收 | 热命中延迟之外补全量覆盖率、达成率和所有意图终态 | 已纳入 12.1.1 |
| R07 | P0 | QoE/拖动 | 精确 Seek 误差定义，暂停/短视频/结尾/连滑分场景验收 | 已纳入 6.3、12.1 |
| R08 | P1 | MP4/架构 | 复用原生解析器；区分普通 MP4/fMP4，大 moov 不硬套固定头部预算 | 已纳入 3.1、7.2.1/7.2.2 |
| R09 | P1 | 原生/QoE | 帧提交与实际可见分级；就绪可失效；Surface 重建重新确认 | 已纳入 4、10 |
| R10 | P1 | 原生 | 音频租约有原生确认及受代次约束的回滚，统一 native 执行边界 | 已纳入 9、9.1 |
| R11 | P1 | MP4/调度 | 后台写锁/长请求导致优先级反转；加继承、分块及有界旁路 | 已纳入 7.4 |
| R12 | P1 | MP4/权限 | URL 过期、授权租约和缓存字节寿命分开，不随签名刷新浪费有效缓存 | 已纳入 2、7.2 |
| R13 | P1 | 架构 | 按资源/设备/渲染模式协商能力，不只用全局布尔值 | 已纳入 3.1、10 |
| R14 | P1 | QoE/实施 | MP4 L2、Feed、最终 Seek 同批闭环；HLS 后置 | 已纳入 13 |
| R15 | P1 | QoE/灰度 | 受控缓存/热状态对照、成本门槛、分层关闭及会话边界回退 | 已纳入 11、12 |
| R16 | P2 | 原生/范围 | 实际 codec/总内存计数、低端单解码器路线、首期少拆包 | 已纳入 5.1、7.3、10 |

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

- [S14 Media3 格式分层与支持](https://developer.android.com/media/media3/exoplayer/supported-formats)
- [S15 Media3 编码样本预载说明](https://developer.android.com/blog/posts/elevating-media-playback-introducing-preloading-with-media3-part-1)
- [S16 Media3 CacheKeyFactory](https://developer.android.com/reference/androidx/media3/datasource/cache/CacheKeyFactory)
- [S17 Apple 按区间供数与请求完成](https://developer.apple.com/documentation/avfoundation/avassetresourceloadingdatarequest)
- [S18 Flutter Surface 生命周期回调](https://api.flutter.dev/javadoc/io/flutter/view/TextureRegistry.SurfaceProducer.Callback.html)
- [S19 Apple 取消待处理 Seek](https://developer.apple.com/documentation/avfoundation/avplayeritem/cancelpendingseeks())
- [S20 Media3 共享组件与窗口管理](https://developer.android.com/blog/posts/elevating-media-playback-a-deep-dive-into-media3-s-preload-manager-part-2)
