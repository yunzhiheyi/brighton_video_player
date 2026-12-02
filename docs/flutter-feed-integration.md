# 竖屏短视频 Feed 接入

目标是可嵌入 Flutter 业务的整页上下滑动视频流。`BrightonFeedView<T>` 管翻页、进度拖动、顶部下拉刷新和触底状态，`BrightonFeedController<T>` 管接口请求、列表和最新播放选择；iOS / Android 适配器各管理最多三个原生播放器。Housebell 演示也使用这个公开组件。

```dart
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:brighton_video_player/brighton_feed.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';
import 'package:brighton_native_avfoundation/feed_playback.dart';
import 'package:brighton_native_android/feed_playback.dart';

// 在 State.initState 创建并持有，不能在 build 中重复创建。
final feed = BrightonFeedController<PropertyVideo>(
  playback: Platform.isIOS
      ? BrightonIOSFeedPlayback()
      : BrightonAndroidFeedPlayback(),
  itemId: (item) => item.id,
  mediaBuilder: (item) => BrightonFeedMedia(
    source: item.authorizedMediaSource, // MediaSource：权限范围、版本、URL、ETag
    contentLength: item.contentLength,
  ),
  loadAhead: 2, // 当前项后面还剩两条时，请求下一页
  loadPage: (request) async {
    // 接业务 API；初次/刷新 request.isRefresh=true、cursor=null。
    // 把 request.cancelled 接到 HTTP 客户端的取消令牌可及时停止传输。
    // 插件始终屏蔽失效请求的迟到结果，即使 HTTP 客户端不能取消。
    final response = await api.listVideos(cursor: request.cursor);
    return BrightonFeedPage(
      items: response.items,
      hasMore: response.hasMore,
      nextCursor: response.nextCursor,
    );
  },
);

BrightonFeedView<PropertyVideo>(
  controller: feed,
  posterBuilder: (context, item) => Image.network(item.posterUrl),
  overlayBuilder: (context, item, index) => Stack(children: [
    Positioned(left: 16, bottom: 100, child: Text(item.title)),
    Positioned(right: 16, bottom: 120, child: IconButton(
      icon: const Icon(Icons.favorite_border),
      onPressed: () => favorites.toggle(item.id),
    )),
  ]),
)
```

原生适配器目前用于已知长度、具有强 ETag 或不可变版本证明的渐进式 MP4。

`PropertyVideo`、`api`、`favorites` 是宿主业务类型，组件不绑定房源接口。Housebell 示例按每页 5 条分页本地素材元数据，用来演示同一回调协议；这不是调用 Housebell 分页服务。真实视频仍使用采集到的 Housebell CDN 地址。

完整示例见 [Housebell 共用页面](../example/lib/native_feed_demo_page.dart)。

## 首条进入前预热

在宿主拿到列表第一条视频的元数据、尚未打开 Feed 播放页前（或页面转场期间），可提前调用原生缓存的 `prewarm` 预取前 256 KiB 数据头；如果用户在预热完成前离开列表页，通过 `cancelled` 取消并释放临时租约：

```dart
final cancelPrewarm = Completer<void>();
final prewarm = Platform.isIOS
    ? BrightonIOSRangeCache().prewarm(
        firstItem.authorizedMediaSource,
        contentLength: firstItem.contentLength,
        cancelled: cancelPrewarm.future,
      )
    : BrightonAndroidSharedCache().prewarm(
        firstItem.authorizedMediaSource,
        contentLength: firstItem.contentLength,
        cancelled: cancelPrewarm.future,
      );
```

如需按机型档位调整原生磁盘缓存上限，可在首次读写缓存前调用 `BrightonIOSRangeCache().configure(maxStorageBytes: ...)`（默认 256 MiB）或 `BrightonAndroidSharedCache().configure(maxStorageBytes: ...)`（默认 128 MiB）。

## 插件示例页面接入

`IOSFeedDemoPage`、`AndroidFeedDemoPage` 和共用 `NativeFeedDemoPage` 现在接受可选的 `loadPage`、`routeObserver`。不传 `loadPage` 时仍按本地样本元数据分页；传入时使用同一个公开请求协议接外部数据，页面计数按实际已加载条数显示。业务模型不同于 `VideoSample` 时直接使用上面的泛型组件，无需把业务字段塞进示例模型。

示例 `MaterialApp.navigatorObservers` 已注册 [feedRouteObserver](../example/lib/feed_route_observer.dart)。页面通过 `RouteAware` 在另一个 `PageRoute` 覆盖时调用 `feed.suspend()`，返回后调用 `feed.foreground()` 并保持暂停，由用户点击播放恢复。弹出的菜单不是 `PageRoute`，不会因此暂停。

使用独立或嵌套 `Navigator` 时，必须把该 Navigator 注册的同一个 `RouteObserver<PageRoute<dynamic>>` 实例传给页面。仅创建观察器、没有注册到该 Navigator，不会收到路由覆盖通知。独立 Tab 的可见性仍由宿主管理。跳到另一个原生 Feed 前仍应完成旧 Feed 的 `close()`，路由暂停不能代替释放屏障。

示例返回按钮先等待 `feed.close()`，收到释放完成后才弹出路由；等待期间重复返回不能提前退出。释放失败时保留页面并显示退出失败，不报告释放成功。

双端验收脚本 [feed_host_page_test.dart](../example/integration_test/feed_host_page_test.dart) 使用应用进程内 HTTP 元数据测试服务，视频字节仍来自五个公网 CDN URL。这能验证 HTTP 失败、取消和迟到响应边界，不代表已接入 Housebell 业务接口。

## 交互和播放

- 竖向整页吸附，视频纹理和 Flutter 信息层随页面移动。信息层必须通过 `overlayBuilder` 放到页内；按钮只接管自己的点击区域。业务层可用 `feed.setPlaying()`、`feed.select()` 控制播放与选中项。
- 底部进度条横向拖动预览时间，松手只提交一次 seek；单击不 seek。从进度条开始竖向拖动仍翻页。暂停时拖动保持暂停，播放中拖动恢复既有播放意图。切视频、刷新、后台会撤销旧拖动。
- 前台当前视频独占声音；选择新项后停止旧项声音，新项首帧接管后才按播放意图播放。当前、前一条、后一条最多三槽，方向预测优先准备将去的一侧；预算不足时原生降级。当前缓冲不足时先让路；实际播放恢复后会继续此前被推迟的邻居预载，加载错误仍受重试上限约束。
- 快滑新选择抢占未完成的创建/预载，旧选择迟到不能回跳。临时供数失败只对仍选中的视频追加一次恢复，失败后留在当前页，提供明确重试入口。协议、权限、资源版本错误不自动重试。
- iOS 与 Android 共用 Feed 组件在首次进入后的停靠中，将创建、准备、纹理接管及一次外层恢复共享 16 秒媒体工作预算。第二次尝试只取得剩余时间，250ms 恢复间隔也计入；过期先撤销原生准备/接管并释放候选项，再显示重试。必要的原生控制和资源清理仍须完成，可能增加少量结束时间。点击重试开启新预算，暂停、滑走不复活旧选择。首次进入保持原初始化流程；未声明此策略的自定义适配器保持原策略。此预算只覆盖接管前的媒体工作，不代替播放中的 8 秒停表上限，也不保证缩短公网响应时间。
- 后台停止播放并取消预载，回到前台保持暂停。刷新保留暂停意图。宿主有独立 Tab 或导航可见性时，应在隐藏时调用 `feed.suspend()`，重新显示时调用 `feed.foreground()`；只有 App 生命周期不能判断被另一个 Flutter 路由覆盖。

## 接口状态和释放

- 仅第一条向下拉触发刷新；刷新失败保留原列表与播放。成功替换数据、回到首条，并先释放旧原生会话。
- 分页根据 `loadAhead` 自动触发，同一分页请求去重；追加列表不重置页码、播放器或当前进度。按 `itemId` 去重；末页也应返回可继续检查的 `nextCursor`，空末页响应未提供新游标时保留旧游标。`hasMore=false` 停止自动分页，末尾没有额外的空白播放页。用户在最后一条继续上滑超过 48px，会调用 `feed.checkTail()`，经同一个 `loadPage` 回调检查新数据；此时 `request.isTailCheck=true`。一次手势只触发一次，有新项就追加，空结果提示暂无更多，当前播放不重置。
- 刷新或关闭取消过期分页，超时也发出 `request.cancelled`。分页失败显示重试入口，自动滚动不会无限重试；调用 `feed.loadMore(retry: true)` 可重试分页，末页主动上滑或 `feed.checkTail()` 可重新检查。返回重复/空页却仍声明 `hasMore=true` 会作为分页错误处理，避免请求死循环。
- `isTailCheck` 表示用户主动检查/重试的意图，不能据此忽略游标并直接返回空页；底部失败重试也可能通过此入口发出。服务端仍需按 `cursor` 返回剩余或新增数据。追加本身不重置当前页；响应恰好在持续上滑手势中到达时，用户仍可随该手势滑入新增页。
- 控制器应由页面 State 持有。离开视频路由前 `await feed.close()`，再返回/打开另一个原生 Feed，确保旧播放器和音频释放完成。State.dispose 调用 `feed.dispose()`。View 卸载也有关闭兜底，但异步关闭完成后再开新路由应由宿主显式等待。
- 加载和缓冲复用底部 2px 细线，短暂接管不显示文字，未挂载画面且等待超过 1.2 秒才提示“正在准备画面”。不遮挡原生视频、不拦截翻页；失败提供明确的当前页重试。下一页状态只在列表末尾显示。颜色跟随宿主的 Slider/ProgressIndicator 主题，尊重系统减少动画设置。
- iOS 活动视频缺数时会停表等待补数，期间保留画面和播放意图，持续超过 1.2 秒提示“视频缓冲中”。补足后恢复，手动暂停或换页取消旧等待。单次等待最多 8 秒，超时停止该播放器及供数，显示当前页重试；点击重试才重新创建播放器，迟到数据或播放指令不能复活已失败实例。这不是整条视频的总加载时限，也不保证网络等待消失。
- 进度只更新独立的 `ValueNotifier<BrightonFeedProgress>`；不每 250ms 重建整页信息流。iOS / Android 适配器查询真实原生位置，避免用 Flutter 缓存的播放状态冒充播放进度。`buffering` 由适配器结合原生缓冲提示和实际进度判断，视频时钟正常前进时不显示缓冲细线，默认 false，宿主自定义适配器可以继续兼容。
- 自定义适配器可通过 `BrightonFeedProgress.error` 报告当前项的终止错误，默认 `null`。组件只接收当前项错误，取消其预载并显示重试；避免在错误对象里携带签名 URL 或请求头。
- 若重试初始化被暂停打断，随后 `feed.setPlaying(true)` 会重新选择已失败的当前项，不会仅因活动 ID 相同就恢复旧失败实例。健康同 ID 项直接恢复，其他项的旧错误不触发重建；不新增后台无限重试。
- 取消未结束的选择后，即使健康当前项直接恢复、无需再次选择，邻条预载也会重新获得调度许可。iOS 接管取消或预算到期时，会先按原生中断返回的活动项同步状态，再释放候选，避免下一项因旧播放器记录错位而持续被拒绝；仍保留旧项和目标帧校验。验证见[预载与长列表返滑](playback-engine-batch43-preload-validation.md)。

## 本轮边界

本轮包括可复用 Flutter 接口与交互、两端原生接管和真实素材模拟器回归。不扩展点赞业务、评论系统、推荐算法、横屏播放或装饰性面板。播放器预算和缓存边界不代表所有设备都能无等待；弱网、首次网络取数及低端真机仍需专项验证。

## 预加载策略边界

原生最多三槽，另有当前方向第 2–4 条的数据头窗口：Android 每条最多 256 KiB，iOS 每条 256 KiB 头部加必要时最多 256 KiB 元数据，单个数据工作器，不额外创建播放器。缓冲门槛不满足则延后；新选择、暂停、seek 和离开页面取消无关工作，有用的在途数据头可保留。iOS 现在有 32MiB 内存与 256MiB 持久缓存，仍无法承诺所有冷源毫秒级起播。详细对照见 [短视频策略审计](ios-short-video-strategy-audit.md)。

iOS 数据预取在当前缓冲达到高水位后启动，低于低水位时取消在途任务，等恢复到高水位再尝试，避免阈值附近反复启停。初始高/低水位为 5 秒 / 1.5 秒；临近结尾按剩余时长缩小。该水位只控制额外数据预取，不阻塞首帧；原生邻近帧准备仍有独立门槛。选中冷路径前向缓冲偏好 0.5 秒，首帧接管后 6 秒，待机 2 秒；这些值不是 AVPlayer 的硬性保证。

磁盘缓存位于应用 Caches 目录，可被系统清理。完整片段按资源摘要、ETag、长度隔离，命中后仍检查本次访问授权；磁盘 I/O、校验、原子写入在独立队列执行。失效或损坏回退网络；请求地址已过期时仅允许有效授权内的缓存读取。

iOS 选中冷路径必须先完成 preroll，并在暂停状态取得目标附近的真实 CVPixelBuffer，再进入最长 2 秒的 Flutter 纹理消费等待。仅有缓冲不代表可播放；取消未完成 preroll 曾造成首帧出现而时钟停住。保留的冷帧不会标记为 L3，只有真实消费回执才提交显示和声音授权；旧代次和暂停取消继续生效。

iOS `snapshot(includeRanges: true)` 可按需取得当前供数诊断，包括排队、响应头和首字节等待、HTTP 状态及传输错误；默认快照不增加范围统计查询。传输空闲超时为 8 秒、单次资源上限 15 秒，单次初始化仍不超过 12 秒，并受上述剩余选择预算约束。传输重试仍最多两次，最新选择取消不会等待网络超时。继承 `BrightonFeedPlayback` 的旧自定义适配器可继续只实现 `select`；需要参与共享预算的适配器应同时实现 `selectionTimeout` 和能完成安全清理的 `selectWithin`，不能只给不可取消的 Future 加超时。


iOS 大于 1MiB 的选中冷源在零点首次创建时，会把一个对齐的末尾窗口（最多 256KiB）与 AVPlayer 的初始头部请求并行，以提前取得尾部 moov。该探测不等待完成才初始化；初始化结束立即取消剩余任务，最新选择/暂停/释放同样撤销。预测项继续遵守原有头部与有界元数据预算，三个播放器与两个网络任务上限不变。尾部响应无法通过身份/类型校验时正常回退，不把它当首帧或 L3。

对于非零偏移的短范围播放读取，iOS 保留至少 256KiB、至多 1MiB 的对齐供数余量，避免每个 64KiB 读取都扩展为 1MiB，同时维持音视频连续供数。首次头部与开放式顺序读取仍可用 1MiB。已验证的完整片段发布后，会唤醒同一缓存身份中仍在等待重叠网络请求的读取；读取时再次核对当前授权，未验证的响应和半片段不能参与。可通过 `publishedCacheWakeups` 查看实际唤醒数量。

零点选中并新建的 iOS Feed 冷源在元数据就绪后，下一次非零偏移长播放读取可按平均码率使用一次 1–4MiB、64KiB 对齐的起播窗口，之后恢复原有 1MiB 上限；短读、邻居准备、数据头预取及非零定位不启用，准备就绪/停驻清除。两个并发传输不变，两个活动 HTTP 任务的响应体逻辑缓冲理论上限为 8MiB，额外预读最多 3MiB；缓存仍为 32MiB 内存及 256MiB 磁盘。这主要减少响应延迟较高时的串行往返，不能承诺带宽受限或公网冷源均更快。[验证及边界](playback-engine-batch26-selected-startup-validation.md)

目标帧就绪后，上述起播长读如仍在下载，允许空闲连接再提前读取一次至多 1MiB；没有连续链式预读。它先用低优先级，真实消费可提升，新播放读取需要连接时优先撤销，停驻清除许可；共享传输不恢复旧槽的预读。宿主无需增加接入参数，成本是最多再多取 1MiB 未消费数据。[共享总带宽对照及边界](playback-engine-batch27-continuation-validation.md)

全新播放器的第一次零点准备省去重复 seek；重复准备、已消费帧和非零目标继续走定位与目标帧校验。上述改动没有缩短或取消 preroll、真实纹理消费和单一声音授权检查。


iOS 三槽的供数现在随工作状态停驻/恢复：已准备的邻居和切换时的旧显示槽保留播放器、纹理及读取偏移，取消自己的读订阅和后台余量，不占用新目标的连接。准备、接管与显式定位按需恢复；暂停活动项仍可定位未缓存位置。加载器修订号及准备代次阻止迟到工作恢复旧供数。`snapshot` 的播放器诊断增加 `supplyEnabled`；该字段是供数许可，停止效果应结合真实传输或缓存覆盖观察。

首次进入仍用封面与加载提示，真实目标帧准备完成后交接，不等整条文件下载。网络未供给的冷源仍可能等待，本轮没有调整等待门限来隐藏该情况。详见 [第二十一批](playback-engine-batch21-ios-swipe-supply-validation.md)。


## 本地化提示与自定义错误界面

`BrightonFeedView.strings` 接受不可变的 `BrightonFeedStrings`，覆盖空列表、刷新失败、播放失败、分页失败、尾部检查、加载/缓冲提示及读屏加载标签。各字段默认保留中文；需要完整本地化时，请填齐所有字段。宿主在 `build` 中从自己的 l10n 资源生成文案，并在语言切换时重建视图即可，不需要重建控制器或播放器。

```dart
BrightonFeedView<String>(
  controller: feed,
  overlayBuilder: (context, item, index) => buildOverlay(item),
  strings: const BrightonFeedStrings(
    empty: 'No videos. Pull to refresh.',
    buffering: 'Buffering',
    preparing: 'Preparing video',
    loadingLabel: 'Loading video',
    // 其他字段也可从宿主 l10n 资源填入。
  ),
  errorBuilder: (context, kind, retry) {
    if (kind == BrightonFeedErrorKind.release) {
      return const Center(child: Text('Please reopen this page.'));
    }
    return TextButton(onPressed: retry, child: const Text('Try again'));
  },
)
```

`errorBuilder` 可替换刷新、播放、分页和旧播放器释放失败的反馈区域。提供的 `retry` 沿用原控制器动作；释放失败时为 `null`，新播放器仍不会越过旧资源释放屏障。Feed builder 只接收错误类别和动作，不自动传递原始 URL/请求头或异常对象。默认错误界面与中文文案仍可直接使用。

单播放器无需重写整个 UI delegate：

```dart
BrightonVideoPlayer(
  controller: controller,
  uiDelegate: ModernUIDelegate(
    errorTitle: 'Playback failed',
    retryLabel: 'Try again',
    // 也可提供 errorBuilder: (context, message, retry) => ...。
  ),
)
```

此扩展不改变供数、切换总预算、分页、重试次数或播放器纹理挂载流程；切换语言不会主动重置 Feed。
