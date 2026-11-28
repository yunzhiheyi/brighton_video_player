# MP4 接入、单播放器与 Feed 第三轮验证

日期：2026-11-28。已实现可选播放器数据通道和 Feed 控制面；正式依赖、真实 HTTP、真实视频、原生增强和真机验收仍分开保留。

## 本轮完成

| 部分 | 行为与边界 |
| --- | --- |
| ProgressiveRead | 将完整、开放、固定、尾部 HTTP 范围拆为有界窗口，保留精确字节偏移；取消后不继续获取后续窗口；多范围和非法范围明确失败 |
| Mp4LoopbackProxy | 仅绑定 IPv4 loopback；随机 192 位路由能力令牌；HTTP 输入不能指定上游地址；GET/HEAD、206/416、路由撤销、请求/路由预算；无整块等待的增量输出。仅处理 progressive 资源 |
| RangeVideoCacheAdapter | 业务显式提供授权 MediaSource，核对原 URL 和请求头；上游凭据保留在代理内部，不作为本地原生请求头；原地址回退同样核对授权/URL 过期，不能绕过描述中的访问期限；控制器退出时撤销自己的路由和下载，不关闭共享 loader/cache |
| 下载与缓存 | 默认窗口供数；预取与播放窗口对齐，避免预取无法消费；预缓存与完整下载要求可持久化的版本/授权；显式完整下载有上限，并重新检查实际覆盖，写入失败/淘汰不能伪报完整缓存 |
| Seek | 等待队列中 Seek 优先；槽位满时可取消活动的纯预取；共享请求已被播放消费后不作为纯预取取消；连接结束前继续占用并发槽 |
| 显示更新 | 保留兼容的 controller 通知，另加 presentation 状态信号；周期进度只重建底部栏，避免重建静态 chrome；视频 surface 仍独立监听必要变化 |
| 输出口径 | 暂停 Seek 和尚未真正推进的播放命令不能作为 playbackProgressObserved；封面仍使用进度启发式，不声称原生解码帧、提交帧或真实可见首帧 |
| BrightonFeedSession | 同步激活句柄立即取消；创建的控制器必须对应当前源且 autoPlay=false；先 await 旧控制器 close，再准备新播放器；释放失败阻止下一音频拥有者；过期初始化不能播放或安装 |
| FeedPrefetchCoordinator | Single 无下一条预取；Feed 当前条按需、下一条至多一窗；反向/跳跃立即替换旧目标；无持久化版本或无缓存时不浪费预取流量；关闭协调器不关闭共享 loader |
| 统计 | 激活、完成、取消、失败；Dart 传输层收到的预取媒体体字节含取消前部分；后续非预取读取的缓存字节。不是 TLS/socket 总流量，也不是原生可见帧覆盖率 |

持久化缓存与共享读取使用 ResourceKey；URL 签名不会通过删 query 的方式被合并。一个缓存目录只允许一个 FileSpanCache 所有者，播放器与 Feed 共用 loader/cache/proxy；每个播放器单独创建 RangeVideoCacheAdapter。

## 可选接入

业务 resolver 先产出经过授权的 `MediaSource source`，明确租户/权限范围/内容版本；需要跨请求磁盘复用时，提供正确的强 ETag 或不可变版本承诺。不要为启用缓存虚构版本或权限。

```dart
import 'dart:io';
import 'package:brighton_video_player/brighton_video_player.dart';
import 'package:brighton_video_player/brighton_playback_engine.dart';

final loader = Mp4RangeLoader(
  transport: DartIoRangeTransport(),
  cache: FileSpanCache(cacheDirectory), // Directory，由应用提供
  maxRangeBytes: 256 * 1024,
);
final proxy = Mp4LoopbackProxy(loader);
final controller = BrightonVideoController(
  sourceUrl: source.uri.toString(),
  httpHeaders: source.headers,
  autoPlay: true,
  playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
  cacheAdapter: RangeVideoCacheAdapter(
    source: source,
    loader: loader,
    proxy: proxy,
  ),
);
```

这是一条显式实验路线。默认 auto 仍按既有直连/完整缓存提示选路；新适配器不凭过期的内存完整提示跳过磁盘覆盖验证。初始化/运行失败继承控制器的原地址回退。

Feed 使用同一 loader/proxy：

```dart
final prefetch = FeedPrefetchCoordinator(loader);
final feed = BrightonFeedSession(
  prefetch: prefetch,
  controllerFactory: (source) => BrightonVideoController(
    sourceUrl: source.uri.toString(),
    httpHeaders: source.headers,
    autoPlay: false,
    playbackStrategy: BrightonPlaybackStrategy.proxyPreferred,
    cacheAdapter: RangeVideoCacheAdapter(
      source: source, loader: loader, proxy: proxy,
    ),
  ),
);
final activation = feed.activate(currentSource, next: adjacentSource);
// 下一次滑动直接 feed.activate(...)；可立即 activation.cancel()。
final player = await activation.ready; // 取消返回 null；失败抛出错误。
// 挂载前检查 activation.isCancelled，避免接管已过期的控制器。
```

结束整个页面/引擎时先 `await feed.close()`，再关闭 `prefetch`、`proxy`、`loader`。单播放器用 `await controller.close()`；既有 `dispose()` 保持同步兼容，但 Feed 音频交接需要等待 close。界面应监听 feed 的 controller 变化，切换中用当前样本封面占位。

## 验证结果

- 隔离环境累计 **120 项 Dart/Flutter 测试通过**（上轮 82，本轮新增 38）。源码静态分析通过。
- 8 项 Python 采集/响应校验测试通过，仍不代表实际站点采集完成。
- 使用真实临时文件系统验证缓存读写、预取消费和淘汰。受控 transport 及受控原生播放器验证调度，未运行真实解码。
- 实际复测：本地监听与 127.0.0.1:1087 连接均被本会话拒绝，errno=1；直连 DNS 失败。不能据此断言代理服务损坏。
- `dart run tool/check_range_http.dart` 返回 2；脚本具备 15 项真实 socket 对照，涵盖代理 GET/HEAD、尾部 Range、撤销、慢响应首块先到等，但本轮未执行这些断言。
- 正式发布依赖仍受前两轮记录中的缺包/网络限制；测试通过 Flutter kernel 和无监听端口执行器运行，不能替代正式依赖的标准 flutter test。

## 尚未完成

| 范围 | 缺失内容 |
| --- | --- |
| T02 / T11 / T12 | 正式依赖、真实 HTTP 与可选新路线的实际原生播放验收 |
| T13 / T15 / T16 / T19 | 真实样本首播、Seek、输出恢复、全量切换、缓存覆盖率及成本报告；120 个逻辑测试不提供毫秒性能结论 |
| T20 | 组件仓库没有实际业务 A/B 页面，需该业务工程才能接入 |
| T21–T24 | Media3/AVFoundation 原生共享源、原生帧证据、preroll/L3 Surface 与音频交接、目标设备性能与功耗；当前仍使用既有 video_player 后端 |
| T25 | 至少 12 条可测真实媒体直链、七牛/CDN 配置与 Range 实测；采集器已具备，但本会话无法取得原始 HTML |
| T26 / T27 | HLS 和其他格式专项未实现；MP4 通道拒绝已识别的 HLS/DASH 清单，不将“现有后端可能能播”当成新引擎缓存支持 |
| T28 | 标准发布回归、安装包/版本兼容和真实业务灰度；本轮没有发布新版本 |

继续验证入口为 `./tool/check.sh`；真实样本采集和 Demo 参数见 [example/README.md](../example/README.md)。这些未完成项在任务清单中保留空框。
