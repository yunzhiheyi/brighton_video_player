# Brighton 视频插件：项目结构、技术架构与测试报告

> 整理日期：2026-12-01（Asia/Shanghai）  
> 最新测试记录：第 43 批，2026-11-30  
> 范围：当前工作区代码、已保存的验证记录和 Housebell 演示交付。本文整理时未重新执行播放器测试，未修改播放策略。

## 1. 当前结论

项目已经具备可嵌入 Flutter 业务的竖屏短视频 Feed：整页上下滑动、页内 Flutter 信息层、进度拖动、顶部刷新、分页加载、末页再次查询，以及可选的 iOS / Android 原生三槽预载与接管。

当前应区分两类结果：

| 情况 | 当前结果 | 结论 |
| --- | --- | --- |
| 邻条已完成预解码，命中 L3 接管 | 第 43 批公网正对照为 39 / 71ms；一次到底返回为 56ms | 已就绪成果可以快速复用，不能推广到所有落点 |
| 公网未缓存、未准备的冷素材 | 本轮五条冷起播为 945–5733ms；连续快滑至冷目标为 3701 / 5497ms | 数据尚未到达时仍需等待，尚未达到所有快滑落点毫秒级 |
| 取消后预载不恢复 | 已复现并修复，最终本地用例恢复后 526ms 邻条准备完成 | 有明确代码问题和对照收益 |
| 原生已接管但 Dart 未收到回执，随后取消或超时 | 已修复活动项记录错位；96 项长列表最终返滑通过 | 有明确代码问题和确定时序回归 |
| 播放连续性 | 本地长列表观察窗口无停表；公网一组反向返回仍有约 1036ms 停表后恢复 | 功能检查通过不代表公网零卡顿 |

**目前能确认代码曾存在调度和状态同步问题，也能确认部分长等待主要发生在数据响应到来之前；不能把所有等待都归因于视频文件，也不能把公网问题都归因于播放器。** 历史 HTTP/2 连续无响应的具体责任层、新加坡出口完整正文测试，仍未闭环。

最新依据：[第 43 批验证报告](playback-engine-batch43-preload-validation.md)、[结构化结果](playback-engine-batch43-preload-results.json)、[文件指纹及交付清单](playback-engine-batch43-artifacts.json)。整理时已核对本批两个生产修复文件，其 SHA-256 与交付清单一致。

## 2. 插件组成和运行要求

项目采用“公共 Flutter 包 + 可选原生实现包 + 示例与验证工具”的结构。

| 模块 | 当前版本声明 | 职责与要求 |
| --- | --- | --- |
| `brighton_video_player` | 1.0.2 | 公共控制器、UI、Feed 组件、Dart 数据引擎；Dart ≥3.12.0、<4.0.0，Flutter ≥3.44.0 |
| `brighton_native_avfoundation` | 0.1.0，`publish_to: none` | 可选 iOS 原生 Feed、区间供数、缓存、帧证据；Dart ^3.13.0、Flutter ≥3.47.0、iOS ≥15.0 |
| `brighton_native_android` | 0.1.0，`publish_to: none` | 可选 Android Media3 Feed、共享缓存、帧证据；Dart ^3.13.0、Flutter ≥3.47.0、Android minSdk 24 |
| `example` | 独立示例应用 | Housebell 竖屏演示、集成测试和模拟器构建；普通演示最近交付构建号为 2024 |

根包使用 `video_player ^2.14.1`、`flutter_video_caching ^1.1.6`、`audio_video_progress_bar ^2.0.3`、`crypto ^3.0.6`。两个原生包将 `video_player` 固定为 **2.14.1**，Android 原生实现使用 **Media3 1.9.2**。

原生实现为显式启用的本地包，不能把根包的版本声明理解为原生 Feed 已随 pub.dev 包稳定发布。iOS 实现源自 `video_player_avfoundation 2.12.5`，Android 源自 `video_player_android 2.13.0`，各自保留上游来源、指纹和许可证。内部使用了需要升级复核的播放器标识接口，升级 Flutter / `video_player` 时须验证兼容性。

版本依据：[根包配置](../pubspec.yaml)、[iOS 包配置](../packages/brighton_native_avfoundation/pubspec.yaml)、[Android 包配置](../packages/brighton_native_android/pubspec.yaml)。原生 Feed 的平台范围按插件声明为 iOS / Android；共享 Darwin 源码目录不代表已经完成 macOS Feed 验收。

## 3. 当前目录结构

以下为职责目录，省略生成代码细节、构建产物和各批次重复报告。

```text
brighton_video_player/
├── lib/
│   ├── brighton_video_player.dart       # 总入口：控制器、组件、诊断、Feed
│   ├── brighton_feed.dart               # Feed 公共接口
│   ├── brighton_playback_engine.dart    # 数据与调度基础能力入口
│   └── src/
│       ├── controller.dart             # 通用播放器控制、播放策略
│       ├── bootstrap.dart              # 旧代理的按需初始化
│       ├── cache_adapter.dart          # 旧缓存适配
│       ├── range_cache_adapter.dart    # 可选 Dart MP4 区间缓存适配
│       ├── diagnostics.dart            # 播放诊断
│       ├── frame_evidence.dart         # 帧证据模型与校验
│       ├── feed_session.dart           # 早期/通用 Feed 会话路径
│       ├── widgets/                    # 通用播放器和 UI delegate
│       ├── feed/
│       │   ├── feed_controller.dart    # 列表、刷新、分页、选择与恢复
│       │   ├── feed_playback.dart      # 平台播放边界、媒体与进度模型
│       │   ├── feed_view.dart          # 竖向分页、页内信息层、进度手势
│       │   └── feed_loading_feedback.dart
│       └── engine/
│           ├── resource.dart           # 授权来源、资源身份、字节范围
│           ├── range_protocol.dart     # HTTP Range 响应验证
│           ├── range_transport.dart    # Dart HTTP 传输与取消
│           ├── range_loader.dart       # 区间读取、共享任务与租约
│           ├── span_cache.dart         # Dart 磁盘片段缓存
│           ├── progressive_proxy.dart  # 本地 HTTP MP4 供数
│           ├── feed_work_queue.dart    # 最新任务抢占与资源释放屏障
│           ├── feed_preload.dart        # 原生邻条预解码调度
│           ├── feed_data_preload.dart   # 有界数据头预取
│           ├── feed_prefetch.dart       # 数据预取基础策略
│           ├── feed_supply_failure.dart
│           ├── feed_telemetry.dart
│           └── range_diagnostics.dart
├── packages/
│   ├── brighton_native_avfoundation/
│   │   ├── lib/                        # Dart 后端、Feed 会话、缓存接口
│   │   ├── pigeons/                    # 平台通信定义
│   │   ├── darwin/.../Sources/brighton_native_avfoundation/
│   │   │   ├── BrightonFeedCoordinator.swift
│   │   │   ├── BrightonFeedBufferPolicy.swift
│   │   │   ├── BrightonAssetLoader.swift
│   │   │   ├── BrightonRangeManager.swift
│   │   │   ├── BrightonRangeStore.swift
│   │   │   ├── BrightonRangeDiskCache.swift
│   │   │   ├── BrightonRangePolicy.swift
│   │   │   ├── BrightonPreroll.swift
│   │   │   ├── BrightonPreparedTexture.swift
│   │   │   ├── BrightonFrameProbe.swift
│   │   │   └── TextureBasedVideoPlayer.swift
│   │   └── UPSTREAM.json / LICENSE / README.md
│   └── brighton_native_android/
│       ├── lib/                        # Dart 后端、Feed 会话、缓存接口
│       ├── android/src/main/kotlin/dev/brighton/videoplayer/
│       │   ├── BrightonFeedCoordinator.kt
│       │   ├── BrightonFeedLoadControl.kt
│       │   ├── BrightonFeedOutput.kt
│       │   ├── BrightonSharedCache.kt
│       │   ├── BrightonCachePolicy.kt
│       │   ├── BrightonFrameProbe.kt
│       │   └── texture/、platformview/
│       └── UPSTREAM.json / LICENSE / README.md
├── example/
│   ├── lib/main.dart                   # 演示入口、原生开关、竖屏方向
│   ├── lib/native_feed_demo_page.dart  # 共用 Housebell Feed 页面
│   ├── lib/ios_feed_demo_page.dart
│   ├── lib/android_feed_demo_page.dart
│   ├── lib/video_samples.dart
│   ├── test/                           # 适配器、会话和示例单元测试
│   ├── integration_test/               # 真实原生播放器与滑动用例
│   └── build/demo/                     # 可重新生成的演示配置与归档
├── test/                               # 根包数据协议、调度、组件测试
├── tool/                               # 校验脚本、故障供数、素材与报告工具
└── docs/                               # 接入说明、策略审计、逐批测试证据
```

`lib/src/feed_session.dart` 与两个可选包的 `lib/feed_session.dart` 是不同层次的实现。新业务应从 `BrightonFeedController` / `BrightonFeedView` 与平台适配器接入，避免仅凭同名文件混接旧路径。

## 4. 技术架构

### 4.1 三条播放路径

当前仓库同时保留通用播放、Dart 区间供数和原生 Feed 三条路径，缓存及连接池各有归属。

| 路径 | 核心组成 | 使用方式 |
| --- | --- | --- |
| 通用播放器 | `BrightonVideoController` → `video_player`；可配合旧缓存代理 | 默认官方后端；`auto`、`directOnly`、`proxyPreferred` 等策略 |
| 可选 Dart MP4 Range | `RangeVideoCacheAdapter` → `Mp4RangeLoader` → `FileSpanCache` / `Mp4LoopbackProxy` | 经校验的字节通过本地 HTTP 供给播放器；需要显式启用 |
| 可选原生 Feed | 共用 Flutter Feed → iOS / Android 适配器 → 原生协调器与原生缓存 | 当前 Housebell 原生三槽演示路径 |

通用 `auto` 策略优先直接起播，存在完整缓存时可使用旧代理；`proxyPreferred` 优先代理，初始化失败时可回原地址。该策略不等于自动打开原生 Feed、原生持久缓存或 L3。

```mermaid
flowchart TB
  A[Flutter 业务页面与列表 API] --> B[BrightonFeedController]
  B --> C[BrightonFeedView / 竖向 PageView]
  C --> D[页内 Flutter 信息层与进度手势]
  B --> E[BrightonFeedPlayback 平台边界]
  E --> F[iOS FeedSession / AVPlayer 协调器]
  E --> G[Android FeedSession / Media3 协调器]
  F --> H[AVAssetResourceLoader / 原生 RangeStore]
  H --> I[iOS 内存缓存 / 持久片段缓存]
  G --> J[CacheDataSource / SimpleCache]
  H --> K[公网 MP4 CDN]
  J --> K
  L[独立可选 Dart Range 路径] --> M[RangeLoader / FileSpanCache / 本地 HTTP]
  M --> K
```

iOS 原生供数使用带不透明凭证的 `brighton-ios-range://.../media.mp4` 自定义 URI，经 `AVAssetResourceLoaderDelegate` 处理，**不经过 Dart 本地 HTTP 代理**。Android 原生供数使用 Media3 `CacheDataSource` / `SimpleCache`。三条路径不能按缓存字节或网络连接池“天然共享”来理解。

### 4.2 各层职责

| 层 | 负责 | 输入与输出 |
| --- | --- | --- |
| 业务层 | 视频元数据、权限、签名 URL、分页 API、点赞/收藏等业务 | 提供 `MediaSource`、长度、封面和游标；接收用户操作 |
| Flutter Feed | 手势、列表、刷新、分页、选择、错误提示、页面生命周期 | 调用平台播放边界；忽略过期请求及选择结果 |
| 调度层 | 最新选择优先、邻居预测、数据预取、取消与释放 | 保留当前有效任务，停止被替代的工作 |
| 原生协调器 | 播放器槽位、准备、目标帧接管、唯一声音归属 | 保持原生对象与 Dart 状态一致 |
| 供数与缓存层 | Range 校验、复用、优先级、缓存、超时 | 只向播放器发布已验证的完整片段 |
| 证据层 | 原生时间、资源身份、PTS、纹理消费和诊断 | 支持区分等待发生在数据、准备或接管阶段 |

## 5. 快滑、三槽预载与接管

### 5.1 三槽的含义

共用 iOS / Android Feed 适配器均以 `maxPlayers: 3` 打开原生会话：当前播放项，以及两侧可复用的邻近项。低层会话接口还支持两槽协商；不能以其默认参数推断共用 Feed 仍只使用 AB 两槽。

1. 当前项先取得供数和播放资源；预测按滑动方向优先准备下一侧。
2. 邻条准备时暂停并静音，完成源初始化、必要缓冲和目标帧准备。
3. 命中时保留同一播放器、媒体项、纹理或 Surface，经资源、代次、目标帧校验后接管。
4. 先停止旧项声音，再按用户播放意图授权新项；同时只允许一个逻辑声音归属。
5. 资源压力可使 L3 降级，继续采用数据预取或冷准备；三槽是上限，不能保证所有设备始终保有三个解码器。

本报告采用的术语：

| 名称 | 含义 | 不可推导出的结论 |
| --- | --- | --- |
| SDK 冷源 | 本次目标在 SDK 的起始缓存为 0 | CDN 也冷、源站一定回源 |
| L2 / 数据命中 | 部分或完整字节已在客户端缓存 | 已完成解码、已具备目标首帧 |
| L3 / 预解码接管 | 有匹配资源及目标帧的已准备原生播放器可复用 | 任意快滑落点都会命中 |
| 首帧纹理交付 | 原生目标帧交给 Flutter 纹理消费者 | 操作系统实际屏幕已经显示该帧 |

### 5.2 最新选择抢占

`FeedWorkQueue`、Feed 控制器修订号及原生准备代次共同约束有效工作。新落点替代旧选择，迟到的初始化、准备、网络或接管结果不能把画面切回旧项。取消等待和释放资源分别处理，后续任务需遵守必要的释放屏障。

邻居预测默认先等待约 120ms 稳定窗口，再做有界重试。另有当前方向第 2–4 条、最多三条的数据头窗口，单工作器执行，不增加播放器：Android 每条最多 256KiB；iOS 每条 256KiB 头部，加必要时最多 256KiB 元数据。完成记录最多保留 32 项。

当前视频缓冲不足时，预测 I/O 让路；实际播放恢复后可继续此前推迟的预载。连续快滑期间若前一选择尚未完成，下一目标可能没有足够准备时间，此时应记录为未预载冷落点。

### 5.3 选择失败和播放中缺数

| 策略 | 当前实现与边界 |
| --- | --- |
| iOS 单次初始化 | 最长 12 秒，仍受本次选择剩余预算约束 |
| iOS 后续停靠共享预算 | 共用 Feed 控制器调用 `selectWithin`，创建、准备、接管及一次外层恢复共享 16 秒；250ms 恢复间隔计入 |
| 首次进入 | 保留首次初始化策略，不套用上述后续停靠总预算；用封面及加载提示等待真实帧 |
| 临时供数失败 | 仅对仍被选中的项追加一次恢复；权限、协议、版本错误不自动重试 |
| 播放中断粮 | iOS 约低于 100ms 前向缓冲时停表，补至约 500ms 后恢复；近结尾按剩余长度调整 |
| 停表上限 | 单次最多 8 秒；超时停止该实例并提供当前页重试，手动暂停或换页撤销旧等待 |
| 取消 / 到期 | 先中断相关原生工作并清理候选；必要控制与释放可超过媒体工作预算 |

16 秒预算不是所有平台的通用上限，也不是整条视频播放时长上限。直接调用普通适配器 `select()` 不会自动获得控制器维护的共享预算。

## 6. 原生供数和缓存

### 6.1 iOS

`BrightonRangeManager` 管授权来源与租约，`BrightonAssetLoader` 接收 AVPlayer 读取，`BrightonRangeStore` 在串行状态队列上管理请求、缓存、订阅和优先级；磁盘操作使用独立队列。

| 项目 | 当前值 / 行为 |
| --- | --- |
| 网络任务 | 一个原生 URLSession，最多 2 个活动 HTTP 任务；当前真实读取优先 |
| 取消计数 | 等待底层取消完成后再释放任务名额，避免名义上取消、实际继续超额传输 |
| 缓存块 | 64KiB；通常前向供数窗口不超过 1MiB，短范围读取按需求调整 |
| 零点选中冷源 | 可并行探测最多 256KiB 尾部元数据；初始化结束或选择取消后撤销剩余探测 |
| 起播窗口 | 符合条件时一次 1–4MiB 起播读取；目标帧就绪后可再有一次最多 1MiB 延续，不连续链式整片下载 |
| 内存片段缓存 | 32MiB：启动/元数据 20MiB，正文 12MiB |
| 持久片段缓存 | 256MiB：启动/元数据 64MiB，正文 192MiB；LRU，7 天空闲过期 |
| 磁盘可靠性 | 完整且验证通过的片段原子写入；读取校验摘要；损坏或缺失按未命中处理 |
| 传输门槛 | 空闲 8 秒、单次资源 15 秒，传输重试最多两次；取消不等待网络超时 |
| 额外数据预取水位 | 高水位 5 秒、低水位 1.5 秒；接近结尾缩小，低水位撤销推测任务 |
| AVPlayer 前向缓冲偏好 | 选中冷路径 0.5 秒，首帧后 6 秒，待机 2 秒；属于偏好提示 |

已准备的邻居和暂留的旧显示槽可停驻供数，同时保留播放器与读取状态；恢复准备、接管或定位时再启用。内存和磁盘覆盖需按区间并集统计，同一字节不能重复计入可用数据。总缓存字节数也不等于从播放点开始连续可用的字节数。

### 6.2 Android

原生 Media3 路径通过 `BrightonSharedCache` 管理进程共享的 `SimpleCache`，通过 `BrightonFeedCoordinator` 管理槽位、音频归属、准备和接管。当前共享缓存容量为 32MiB LRU，数据头预取最多一个运行任务和两个排队任务，每任务最多 256KiB。

Feed Texture 路径的 `DefaultLoadControl` 当前配置为最小缓冲 1500ms、最大缓冲 5000ms、开始播放 250ms、重新缓冲后恢复 1000ms，目标字节 2MiB，并优先满足时间阈值。`BrightonFeedLoadControl` 进一步限制待机槽约一秒的缓冲，停驻槽不继续取数。这些参数与 iOS 策略独立。

两端自定义授权缓存 / 原生 Feed 的当前验证范围是渐进式 MP4。底层依赖含有 HLS、DASH 等模块，不表示这套自定义缓存和接管已完成相应格式或 DRM 验收。

### 6.3 Dart 可选缓存的边界

`FileSpanCache` 默认总量 512MiB、单片最大 1MiB、最多 1024 条记录，供独立 Dart Range 路径使用。它与 iOS 的 256MiB 原生持久缓存、Android 的 32MiB 原生缓存分属不同实现；启用路径不同，不能合并描述为一个全平台缓存。

主要源码：[iOS 供数目录](../packages/brighton_native_avfoundation/darwin/brighton_native_avfoundation/Sources/brighton_native_avfoundation/)、[Android 原生目录](../packages/brighton_native_android/android/src/main/kotlin/dev/brighton/videoplayer/)、[Dart 区间缓存](../lib/src/engine/span_cache.dart)。

## 7. 资源身份、权限和数据正确性

`ResourceKey` 使用租户、权限域、内容 ID、资源版本、清晰度版本、资源种类及变换条件组成稳定摘要；`MediaSource` 单独携带实际 URL、请求头、强 ETag 和请求/访问到期时间。

- 缓存按稳定资源身份、强 ETag、已知长度隔离；不能通过删除签名查询参数猜测两个地址是同一资源。
- 在途共享还核对实际 URL 和规范化请求头；一个订阅取消不应误取消其他仍有效的读取。
- 原生 Feed 接入需要已知长度和强 ETag；公共数据模型还可表达不可变版本证明，其可用性取决于具体适配路径。
- 校验 HTTP Range 状态、`Content-Range`、总长度、ETag、类型与编码后才发布字节；部分响应和错误版本不能作为有效缓存。
- 请求 URL 过期与访问权限过期分别判断；权限撤销后，宿主还需停止已经缓冲在播放器里的播放。
- 缓存元数据和导出诊断不应保存签名 URL、凭证、请求头或原生能力令牌。

业务后端应返回可用于授权解析的媒体元数据，组件不根据 URL 自行推断业务权限。协议和缓存身份定义见 [resource.dart](../lib/src/engine/resource.dart) 与 [range_protocol.dart](../lib/src/engine/range_protocol.dart)。

## 8. Flutter 业务接入和交互

### 8.1 公开接入边界

```dart
// 业务类型 PropertyVideo、api、authorizedMediaSource 由宿主提供。
// 在页面 State 中创建一次，不能在 build 中反复创建。
final feed = BrightonFeedController<PropertyVideo>(
  playback: Platform.isIOS
      ? BrightonIOSFeedPlayback()
      : BrightonAndroidFeedPlayback(),
  itemId: (item) => item.id,
  mediaBuilder: (item) => BrightonFeedMedia(
    source: item.authorizedMediaSource,
    contentLength: item.contentLength,
  ),
  loadAhead: 2,
  loadPage: (request) async {
    // 将 request.cancelled 连接到业务 HTTP 客户端的取消机制。
    final page = await api.listVideos(cursor: request.cursor);
    return BrightonFeedPage<PropertyVideo>(
      items: page.items,
      hasMore: page.hasMore,
      nextCursor: page.nextCursor,
    );
  },
);

BrightonFeedView<PropertyVideo>(
  controller: feed,
  posterBuilder: (context, item) => Image.network(item.posterUrl),
  overlayBuilder: (context, item, index) => PropertyOverlay(item: item),
);
```

示意代码的导入与完整生命周期示例见 [Flutter Feed 接入说明](flutter-feed-integration.md)。原生包需要作为宿主的本地路径依赖接入。

### 8.2 已实现交互

| 交互 | 当前行为 |
| --- | --- |
| 上下滑动 | 竖向整页吸附；视频和页内 Flutter 信息层随页面移动 |
| Flutter 业务信息层 | 通过 `overlayBuilder` 放入每一页；按钮只接管自身点击区域 |
| 拖动进度 | 横向拖动预览，松手一次 seek；从进度条开始竖拖仍可翻页；暂停意图保留 |
| 顶部下拉 | 仅第一条下拉刷新；失败保留列表与播放，成功替换并回首条 |
| 自动分页 | 默认剩两条时调用下一页；去重并屏蔽迟到结果，追加不重建当前播放器 |
| 最后一条继续上滑 | 超过触发距离后调用 `checkTail()`，沿用游标且 `isTailCheck=true`；有新数据追加，空结果提示“暂时没有更多视频” |
| 分页异常 | 显示重试；空页/重复页却声明仍有更多会报分页错误，避免无限请求 |
| 加载提示 | 底部 2px 细线；等待超过约 1.2 秒再显示准备或缓冲文字，不阻塞翻页 |
| 播放进度更新 | 独立 `ValueNotifier`，避免因周期位置查询重建整页业务信息层 |
| 离开和返回 | 暂停/后台取消无关工作；离开前等待 `feed.close()`，再开下一原生 Feed；最后 dispose |

Housebell 示例已使用这套公开组件，示例应用固定 `portraitUp`。目前分页回调仍按本地素材元数据模拟，**未接真实 Housebell 列表分页后端**；视频本身使用提供的公网素材地址。

CDN 预取属于 CDN / 后端发布链路，与客户端邻条预载是两个机制。当前没有视频发布后端目录，自动热点预取未接入真实发布流程，也没有对所有视频执行自动 CDN 预取。华南空间保持现状。

## 9. 当前测试报告

### 9.1 测试环境与口径

| 项目 | 第 43 批记录 |
| --- | --- |
| 日期 | 2026-11-30，Asia/Shanghai |
| 主要集成平台 | iOS 模拟器 iPhone 18 Pro，iOS 27.0，竖屏 |
| 普通演示 | 构建 2024；截图 1206×2622；保留整页上下滑动 |
| 数据组 | 五个既定公网 URL；长列表使用原字节本地副本及独立缓存身份 |
| 新加坡条件 | 当前主机出口未认证为新加坡；没有完成新加坡同节点完整读取 1MiB 的闭环验收 |
| 计时 | 公网快滑从最后松手到首帧纹理；长列表从拖动开始到首帧纹理；两者不直接作差 |
| 画面证据 | 目标资源身份、PTS 和原生纹理消费者回执；不是操作系统物理屏幕逐帧采样 |

iOS `texture_buffer_provided` 表示新 CVPixelBuffer 已交给 Flutter 纹理消费者，测试还核对目标 PTS 附近帧。Android 的含 PTS 渲染前回调与不含 PTS 的首帧回调分别记录，不能拼接成更强证据。逻辑唯一声音归属与静音/速率校验不等于硬件音频实测。

### 9.2 自动检查

第 43 批最终完整 `tool/check.sh` 退出码为 0：

| 检查项 | 结果 |
| --- | --- |
| 根包 Dart / Flutter 测试 | 213 项通过 |
| 示例单元 / 组件 / 会话测试 | 123 项通过 |
| Python 工具测试 | 94 项通过 |
| 真实 HTTP 协议检查 | 16 项通过 |
| 根包与示例静态分析 | 均通过 |
| 原生辅助检查 | 帧、iOS 区间策略、磁盘缓存、供数优先级、准备纹理检查通过 |

首次新增测试有一处静态提示，修正后重跑通过，失败日志保留。上述数字不是本次文档整理重新运行的结果，也不包含“两个平台全部真机验收”的含义。完整脚本本身不自动执行所有模拟器集成测试或 Android 原生构建。

### 9.3 本轮两个代码修复及收益

| 问题 | 原始复现 | 保留修改 | 最终验证 |
| --- | --- | --- | --- |
| 选择取消后邻条预载被旧标记长期阻止 | 正常本地供数、恢复播放后观察 4011ms 邻条仍未准备；两个控制器用例失败 | 取消清除旧选择标记；预测前先保护仍进行中的真实选择 | 最终组合版 526ms 邻条就绪，后续 L3 接管；预载单独候选两轮为 177 / 189ms |
| 接管提交后取消，活动项记录错位 | 96 项正向通过，反向至第 81 项目标已准备却连续接管 unavailable | 根据原生中断回执同步活动项，再释放候选，保留原生一致性校验 | 两个确定时序用例由失败转通过；iOS 会话 30 项通过；长列表原失败点恢复 |

本批生产代码只修改 `lib/src/engine/feed_preload.dart` 与 `packages/brighton_native_avfoundation/lib/feed_session.dart`。三槽、水位、预载延迟、连接池、HTTP 超时和 16 秒预算未调整。526ms 为最终本地用例值，不是所有公网邻条的准备保证。

### 9.4 96 项列表、分页及到底返滑

| 指标 | 最终结果 |
| --- | --- |
| 列表 | 96 个独立缓存身份，五个本地 URL、四份不同媒体文件 |
| 请求 | 20 次正常分页，另一次末页查询，复用游标 96 |
| 手势 | 95 次正向 + 1 次触底上滑 + 95 次反向，共 191 次竖向手势 |
| 观察点 | 96 个正向项 + 7 个反向停靠，共 103 个，全部通过 |
| 后续帧 | 206 张；每点两张，PTS 差 >350ms |
| 用时 | 157358ms，约 157.36 秒 |
| 资源窗口 | 采样播放器最多 3；数据头完成记录最多 32 项 |
| 缓存统计 | 98 个停靠有可选统计、5 个缺失；最高导出磁盘驻留 267244334B，约 254.9MiB |
| 连续性及释放 | 观察窗口无停表；结束关闭完成 |

| 反向停靠 | 拖动开始至首帧 | 状态 |
| --- | --- | --- |
| 第 95 项 | 90ms | L3 reuse |
| 第 81 项，原失败点 | 194ms | 部分缓存，cold |
| 第 65 项 | 200ms | 部分缓存，cold |
| 第 49 项 | 151ms | 部分缓存，cold |
| 第 33 项 | 167ms | 部分缓存，cold |
| 第 17 项 | 165ms | 部分缓存，cold |
| 第 1 项 | 118ms | 部分缓存，cold |

该用例证明本轮列表、状态、窗口和回切修复通过；不是 96 份不同视频的兼容测试，也不是长时真机内存、发热、功耗或硬件音频验收。导出缓存计数不是进程 RSS 或操作系统实际磁盘块占用。

### 9.5 五个公网素材

当前五条地址使用后续替换过高码率素材后的组合；序号对应本轮报告：

| 序号 | 素材 | 文件长度 | SDK 冷起播首帧 |
| --- | --- | --- | --- |
| 1 | [production / 1793869842153](https://resource.housebell.co/app/production/video/1793869842153-e391450b44ea3909674ce0a2f7cec2a2_cp.mp4) | 3874295B | 5733ms |
| 2 | [production / 1794561449922](https://resource.housebell.co/app/production/video/1794561449922-38c12edfffb23ba78c2a93b9810e7aa6_cp.mp4) | 4370123B | 962ms |
| 3 | [staging / 1793347346091](https://resource.housebell.co/app/staging/video/1793347346091-4d17b295e41674cacf96a33a1f82a9de_cp.mp4) | 2471314B | 1195ms |
| 4 | [staging / 1793689749046](https://resource.housebell.co/app/staging/video/1793689749046-0b00cc2aa4631660ec8b80bef45580f9_cp.mp4) | 2917651B | 945ms |
| 5 | [production / 1794562950771](https://resource.housebell.co/app/production/video/1794562950771-1845906cbbb303f77a5cdcfe2443267e_cp.mp4) | 4370123B | 1378ms |

五个 URL 对应四份不同文件，第 2、5 条原字节相同。各次冷起播 SDK 起始缓存为 0，未控制 CDN 缓存。以上是本轮单次观测，不是多轮分位数或服务等级承诺。

共 7 个测试、13 个停靠、20 次手势、52 张后续目标纹理帧，功能断言通过：

| 场景 | 100ms 手势间隔首帧 | 250ms 手势间隔首帧 | 命中状态 |
| --- | --- | --- | --- |
| 连续快滑至第 5 条 | 3701ms | 5497ms | 两次均为缓存 0、未准备的 cold |
| 到底查询后返回第 4 条 | 56ms | 2352ms | L3 reuse / 未准备的 cold |
| 反向回第 1 条 | 103ms | 101ms | 部分缓存，均为 cold 路径 |
| 第 2 条已预解码正对照 | 39ms | 71ms | 两次均为 L3 reuse |

250ms 组反向回第 1 条，首帧后仍发生约 **1036ms 停表并恢复**。第 4 条的 56ms 与 2352ms 分属命中和未命中，不能仅按序号比较后认定同一路径性能退化。

两组快滑至第 5 条，在最后松手前都仍处于上一选择切换中，目标无准备历史、无缓存。片头任务约在松手后 **4 / 8ms** 启动，首段数据约 **3248 / 5035ms** 到达，响应均标记 **Hit**。这能证明本次长等待大部分发生在数据到来之前；仍不能单凭 Hit 判断一定是哪一级网络或 CDN 处理慢。首段数据到达后的剩余时间包含继续供数和播放器准备，不能全算作 CPU 解码。

### 9.6 失败等待预算与未保留的候选

前一批可控持续无响应场景中，失败结束由 24532ms 缩至最终 16110 / 16165ms，减少约 8.4 秒；第 9 秒和第 13 秒恢复的场景仍能自动播放。12 秒总预算候选会过早截断第 13 秒恢复，因此撤回，最终采用 16 秒共享媒体工作预算。

尾部读取禁用实验未取得稳定收益，已撤回；始终新建连接也未取得稳定收益，未作为当前修复。历史公网连续无响应的责任层尚未确认，最近一轮没有复现不等于问题已关闭。

依据：[第 42 批共享预算对照](playback-engine-batch42-selection-budget-validation.md)、[第 41 批连接诊断](playback-engine-batch41-connection-diagnosis.md)、[第 36 批尾部读取对照](playback-engine-batch36-tail-diagnostics.md)、[第 40 批五视频报告](playback-engine-batch40-five-video-report.md)。

## 10. 构建、复核和交付文件

### 10.1 常规代码检查

从仓库根目录运行：

```bash
bash tool/check.sh
```

脚本执行依赖解析、格式检查、根包与示例分析/测试、真实 HTTP 检查、Python 工具测试；存在 `swiftc` 时执行相应原生辅助检查。模拟器集成测试另行运行，需要 Xcode、有效设备、素材配置或本地故障供数服务。脚本可能更新依赖锁文件，不应用它代替发布验收。

### 10.2 iOS 公网回归入口

先进入 `example`，按实际设备及本地配置运行：

```bash
flutter test integration_test/ios_cdn_feed_test.dart \
  -d <iOS模拟器ID> \
  --no-uninstall \
  --dart-define-from-file=<素材配置JSON绝对路径> \
  -r expanded
```

配置需包含用例要求的媒体 URL、长度及强 ETag 等字段。SDK 冷缓存、已预解码命中、部分缓存三组应分别记录，不能用预先填满目标缓存替代冷加载测试。

相关测试入口：[公网 Feed](../example/integration_test/ios_cdn_feed_test.dart)、[预载恢复和长列表](../example/integration_test/ios_preload_long_list_test.dart)、[共享预算故障恢复](../example/integration_test/ios_selection_budget_test.dart)。本地故障供数工具为 [serve_feed_recovery_fixture.py](../tool/serve_feed_recovery_fixture.py)。

### 10.3 最近一次普通演示交付

| 项目 | 记录 |
| --- | --- |
| 构建号 | 2024 |
| 安装包标识 | `com.example.brightonVideoPlayerExample` |
| 归档 | `example/build/demo/brighton-housebell-cdn-ios-batch43-main-simulator.zip` |
| SHA-256 | `93282953f6b28d8e9ba736a42d45b795df2c5a0584b650d78ac7fa777f1a1000` |
| 展示 | 已安装并确认 1206×2622 竖屏播放，保持上下滑动 |

构建产物位于可重新生成目录，交接时应一并携带归档，不能只依赖 Git 中的文档路径。原始测试日志部分位于临时目录，位置和哈希已在指纹清单登记；长期留档应保留结构化结果及对应原始证据。

## 11. 仍需完成的验收与后续判断依据

| 项目 | 当前状态 | 完成依据 |
| --- | --- | --- |
| 公网冷加载及连续性 | 仍有数秒首帧等待及一次约 1 秒停表 | 同一素材、相近链路、多轮对照；记录请求启动、首字节、完整范围、准备、首帧与后续帧 |
| 历史 HTTP/2 无响应 | 责任层未闭环 | 同一节点/请求的客户端传输证据与 CDN 日志关联，不能只据命中状态定责 |
| 新加坡效果 | 无已认证出口的完整 1MiB 同节点重复请求结果 | 完整读完指定 Range 后复测同 URL、同节点，并比对 Hit、Age、首字节及吞吐 |
| 海外热点预取 | 尚未接真实发布流程 | 有发布后端后按热点策略执行，验证任务成功后的真实节点效果和流量成本 |
| Flutter 真实业务信息层 | 组件接口已有，房源业务仍为示例 | 接真实刷新、分页、权限、按钮及页面路由，验证手势和生命周期 |
| 双端真机体验 | 本报告最新集成数据以 iOS 模拟器为主 | 真机可见画面、声音、弱网恢复、长时内存、发热和功耗；Android 单独完成当前版本复验 |
| 发布兼容性 | 原生包仍为显式启用的实验包 | 依赖升级、插件版本元数据、平台构建、许可证及回退方案逐项确认 |

后续代码修改沿用当前准则：先复现、定位等待阶段，再做有界改动和同条件对照；收益不能成立就撤回。优先处理确定的状态错误、资源泄漏、无效等待与恢复失败。单纯扩大预载、反复换连接或缩短超时，不作为已有收益。

## 12. 文档与证据索引

| 用途 | 文件 |
| --- | --- |
| Flutter 业务接入 | [flutter-feed-integration.md](flutter-feed-integration.md) |
| iOS 短视频策略对照 | [ios-short-video-strategy-audit.md](ios-short-video-strategy-audit.md) |
| 最新验证文字报告 | [playback-engine-batch43-preload-validation.md](playback-engine-batch43-preload-validation.md) |
| 最新结构化原始结果汇总 | [playback-engine-batch43-preload-results.json](playback-engine-batch43-preload-results.json) |
| 最新指纹、日志与归档信息 | [playback-engine-batch43-artifacts.json](playback-engine-batch43-artifacts.json) |
| iOS 失败重试预算 | [playback-engine-batch42-selection-budget-validation.md](playback-engine-batch42-selection-budget-validation.md) |
| 连接诊断 | [playback-engine-batch41-connection-diagnosis.md](playback-engine-batch41-connection-diagnosis.md) |
| 历史五视频公网失败 | [playback-engine-batch40-five-video-report.md](playback-engine-batch40-five-video-report.md) |
| 历史任务与逐批记录 | [playback-engine-tasks.md](playback-engine-tasks.md) |
| 检查入口 | [tool/check.sh](../tool/check.sh) |

早期批次和部分原生包说明保留了当时的两槽 / L3 待办状态；当前能力应按本报告日期、现行源码和对应最新证据判断。历史记录用于追踪演进，不能把旧待办或旧测试值直接当作当前结论。
