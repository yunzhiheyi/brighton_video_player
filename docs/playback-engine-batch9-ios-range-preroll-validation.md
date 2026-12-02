# 第九轮原生子批次 D：iOS 区间供数与 preroll

日期：2026-11-29。继续 T22 的 MP4 原生加载与准备部分，保留原任务验收口径。默认官方后端未切换；启动、全屏与返回继续保持竖屏。T21/T22/T23 整体尚未验收，preroll 不等同于 L3 接管或可见画面证据。

## 实现范围

本地 `brighton_native_avfoundation` 增加 `IOS_RANGE_PREROLL=true` 独立开关，注册带资源身份、强 ETag、已知长度的 MP4 源租约。原始 URL/headers 留在内存，通过不可持久化的能力 URI 创建 AVURLAsset；每个播放器保留自己的 AVAssetResourceLoader delegate。原生预取和实际播放共用同一个进程内区间存储，不经过 Dart 预取或本地 HTTP 代理。

- 内容信息提供已授权的文件长度和 MP4 类型。数据窗口从 max(requestedOffset,currentOffset) 开始，按请求长度/requestsAllDataToEndOfResource 和已知 EOF 界定，逐段 respond；currentOffset 必须连续，只有窗口全部满足才 finishLoading。已观察到取消的请求不再 respond/finish。
- 缓存键绑定资源摘要、强 ETag 和长度；在途请求还绑定完整 URL 与标准化凭证。每单元最多 64 KiB，可向消费者增量供数，不等完整单元下载；完整且验证成功后才发布为缓存。一个短请求正常完成后，可以继续填完当前有界单元以备复用。
- 进程内 LRU 上限 32 MiB / 512 单元，网络最多 2 个活动 + 8 个排队操作，订阅最多 64；单 loader 最多 8 个待完成请求，单 engine 最多 32 个租约、3 个预取任务。预取单任务最多 256 KiB，64 KiB 对齐或对象尾部。无磁盘持久化，不宣称跨进程缓存复用。
- 取消/释放仅撤销自己的订阅；其他订阅可继续消费同一在途字节。无人使用的请求在取消前从可复用索引移除，避免新请求误加入取消中的任务；连接槽持续计费至 URLSession 确认停止。队列真正开始请求时再次校验授权/地址有效期。
- HTTP 在供数前核对 ETag、identity、MP4 MIME、Content-Length、精确 Content-Range 和总长，拒绝重定向。完整 200 只接受从 0 读取整个对象；区间请求要求正确 206。请求使用 If-Match，地址、凭证和令牌不写入报告。
- preroll 仅在 player/item ready、rate=0、当前位置与目标误差不超过 200ms 时按 1× 准备。返回独立的 `preroll_prepared_not_output` 凭据，包含 playerId、资源摘要、票据/代次、目标/当前位置与零速率，不携带 PTS、不产生输出事件、不自动播放。
- 新 Seek、播放、暂停、速率/时间变化、后台和销毁使准备失效；旧取消不能撤销新票据，迟到回调不能恢复旧代次。原生准备等待上限 8 秒，Dart 10 秒超时会发取消。current() 重新核对位置、速率、访问授权和代次。
- 已注册源过期时通过 loading request 失败返回，先让上游取得播放器 ID，以便失败实例正常释放。对区间源的帧观察在原生侧核对实际源摘要/授权，错误帧绑定被拒绝且不推进有效票据。

接口、预算、生命周期及限制作了独立说明：[原生契约](../packages/brighton_native_avfoundation/RANGE_PREROLL.md)、[Dart 适配](../packages/brighton_native_avfoundation/lib/range_cache.dart)。依据 Apple 的 [ResourceLoader delegate](https://developer.apple.com/documentation/avfoundation/avassetresourceloaderdelegate)、[增量 respond 与 currentOffset](https://developer.apple.com/documentation/avfoundation/avassetresourceloadingdatarequest/respond(with:))、[preroll 状态与速率前提](https://developer.apple.com/documentation/avfoundation/avplayer/preroll(atrate:completionhandler:))。保持原有 iOS 15 / Flutter >=3.47 / Dart >=3.13 下限，扩展仍锁定 video_player 2.14.1；testing-only playerId 仅在隔离适配器使用，升级必须复核。

## 运行中发现并修复的边界

连续 Seek 后快速切页暴露了本地扩展中一个继承的状态通知竞态：旧 item 的异步初始化回调在释放后继续进入 ready 断言。现于等待前后检查 disposed、event listener 与当前 item 身份，单次保留初始化槽后再附加输出；旧缓冲/状态回调也检查所属 item。修复后重跑冷缓存连续 Seek 和竖屏页面进入/返回通过，未修改 pub cache 或官方后端源码。

旧三路线回归还暴露了预期取消越过异步清理边界的未处理错误。Dart 传输层现在接住 request.done 的私有完成错误，代理仅在断开/撤销时收束 RangeRequestCancelled，迭代器取消清理处理同类错误；仍向连接中的读租约交付错误，其他错误不被这条规则吞掉。新增带取消清理错误的读租约测试，以及 TCP 打开前取消的真实 HTTP 对照；重新执行三路线通过。

Swift 独立契约也核验 UTF-8 层面的 CR/LF 拒绝、头部冲突、强验证器和长度界限，避免把字符串字符判断误当作字节级控制字符校验。

## 实际原生证据

iPhone 18 Pro / iOS 27.0 / ARM64 Simulator，Xcode 27.2。两个本地 8 秒 H.264/AAC MP4（faststart 和尾部 moov），每个 726,833 字节，源为开发机 loopback HTTP。每轮采用独立资源命名空间；比较的是同进程不同源租约/播放器会话，不是真实签名 CDN 或进程重启验收。

| 场景 | 本次结果 |
| --- | --- |
| 冷缓存增量供数 | 观察到 arm 后新纹理缓冲区 PTS 0ms 时，上游已接纳 20,480 字节，实际 respond 20,482 字节，完整缓存覆盖为 0；无需等待整个 64 KiB 单元或文件 |
| faststart 完整预取 → 新地址/租约播放 | 预取 726,833 字节；播放上游读取 0，缓存读取累计 857,907、respond 792,371 字节；服务端媒体请求 12 → 12；从缓存播放到结束 |
| 尾部 moov 完整预取 → 新地址/租约播放 | 同上；服务端媒体请求 12 → 12；从缓存播放到结束 |
| 目标帧与准备 | 两素材各 2000ms / 6000ms 原生位置与新像素缓冲区 PTS 通过；4 份 preroll ready 凭据均在暂停状态，类型保持“准备” |
| 共享取消 | 两租约同一区间在途共享；取消/释放一个，另一预取仍完成 64 KiB，服务端只有 1 个媒体请求 |
| 错误响应与身份 | 错误 ETag/Content-Range 不提交缓存；其他权限或验证器不命中；过期源失败可释放；错误帧绑定被拒绝 |
| 准备失效 | Seek、取消、播放、销毁清除 current；旧取消保留新的准备，迟到准备不夺回当前操作 |
| 冷缓存连续 Seek | 先发起 75% 再改 25%，最终原生位置 2000ms、目标新缓冲区匹配；记录真实非零偏移与请求取消，未用 Dart 猜测时间到字节映射 |
| 竖屏演示 | 预取、准备 25%、取消准备、播放、暂停、75% Seek 与连续返回通过；先释放，再恢复单播，页面比例保持竖向 |

冷缓存 respond 比唯一上游体多 2 字节，是起始探测字节在同一受控会话中复用。缓存读取/供数都是累计值，Seek/探测可能重复；读取后遭取消的块不一定被 respond，所以两计数可不同，不能把它们当成唯一网络字节。网络成本归属发起租约；幸存共享订阅的上游计数为 0 也不意味着没有网络流量，另用服务端媒体请求计数复核。

[原始报告](playback-engine-batch9-ios-range-preroll.json) 保留已结束窗口的起止/供数字节/结果、四项目标帧与准备上下文；窗口记录最多 64 条并记录丢弃数。[独立复核摘要](playback-engine-batch9-ios-range-preroll-summary.json) 拒绝提前结束、错资源/目标、把准备伪造成输出、无效计数、额外回源、取消或竖屏证据缺失。

新纹理缓冲区是 `texture_buffer_provided`，不是 OS 已显示或精确画面内容验证。preroll ready 是准备结果，不能升级为纹理或可见首帧。native uptime 与 Dart elapsed 没有时钟映射，本批不计算可见延迟、功耗或提速比例。缓存数据流量不含 HTTP 头、系统缓冲和未接纳的故障响应字节。

## 回归与产物

`bash tool/check.sh` 通过：主库 156 项 + Demo 58 项，共 **214 项 Flutter 单元/组件回归**；格式、双包静态分析、16 项真实 HTTP、36 项 Python、原有 Swift 帧探针与新增 8 组 Swift 区间/准备契约检查通过。

实际 iOS 集成共 8 项区间/准备/交互检查，加 2 项默认官方后端共存及三路线帧回归。三路线原生位置/释放和逐项新纹理缓冲区观察均为 30/30，无所选路线回退。见 [旧路线原始回归](playback-engine-batch9-ios-range-frame-regression.json) 和 [复核摘要](playback-engine-batch9-ios-range-frame-regression-summary.json)。本批未重新执行 Android 设备运行；Android 原生源码未改。

生成启用实验的 iOS Simulator Debug 竖屏演示包，以及实验开启/默认关闭两份 iOS ARM64 Profile 未签名包。设备包只证明编译与架构/最低版本/开关检查，不能直接当成已签名真机验收。[产物与 SHA256 清单](playback-engine-batch9-ios-range-preroll-artifacts.json) 同时保留选定实现、回归源与原始报告指纹。

## 复现

仓库根目录：

```bash
bash tool/create_playback_fixtures.sh
python3 tool/serve_playback_fixtures.py --directory example/build/fixtures --manifest example/build/fixtures/ios-range-defines.json --port 18767 --native-cache-checks
```

另一个终端在 example：

```bash
flutter test integration_test/ios_range_preroll_test.dart -d <ios-simulator-id> --dart-define-from-file=build/fixtures/ios-range-defines.json --dart-define=IOS_RANGE_PREROLL=true --reporter expanded
flutter run --dart-define-from-file=build/fixtures/ios-range-defines.json --dart-define=IOS_RANGE_PREROLL=true
```

进入“iOS 区间与准备”。普通预取只读一个有界预算，不承诺索引齐全或可播放；原生 extractor 继续请求缺口。完整测试日志以 `BRIGHTON_IOS_RANGE_JSON=` 输出报告，页面“复制统计”仅是当前快照。完整缓存复用用例中的 URL 到期字段刻意设为过去，但访问授权仍有效；缺口不得靠过期 URL 回源。

```bash
# 仓库根目录
python3 tool/summarize_ios_range_report.py docs/playback-engine-batch9-ios-range-preroll.json
bash tool/check_ios_range_policy.sh
# example 目录；默认 Profile 省略最后一个 define
flutter build ios --profile --no-codesign --dart-define-from-file=build/fixtures/ios-range-defines.json --dart-define=IOS_RANGE_PREROLL=true
```

本地服务只监听 loopback，故障和媒体计数需 `--native-cache-checks`；模拟器中的 127.0.0.1 指向同机服务，物理手机并非如此。

## 剩余边界

iOS 缓存是进程内内存，不等同持久化/离线缓存或跨进程恢复。原生 Feed 预载接入、prepared player/item 与输出租约接管、音频移交回滚和 T23 L3 尚未实现；不把本批单播放器 preroll 充作 L3。多 engine/长时压力、iOS 15 等更低运行系统、系统级后台/中断与真实业务网络还需专项验收。

至少 12 条业务素材、业务 A/B 页面、双端物理设备、可见目标画面与功耗/内存/发热门禁仍待完成；此前公网 Range 超时/回源结果未撤销。后续按剩余批次推进原生 Feed/接管，并同步真实业务与设备验收。
