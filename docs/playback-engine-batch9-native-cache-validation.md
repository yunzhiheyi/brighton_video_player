# 第九轮原生子批次 C：Android MP4 共享缓存

日期：2026-11-29。继续 T21 的共享数据通道部分。T21/T22 整体尚未完成；本批未实现 iOS ResourceLoader/preroll、prepared MediaSource 接管或 L3。默认官方后端和竖屏演示继续保留。

## 已实现

本地 Android 扩展增加独立 `NATIVE_SHARED_CACHE=true` 开关和“原生共享缓存”演示页。预取与播放使用同一个进程级 Media3 SimpleCache、资源缓存键和 hole 锁；没有另建 Dart 下载副本。各播放器使用相同配置的 CacheDataSource 工厂，未声称复用了 prepared MediaSource 或 decoder。

注册必须提供已授权的完整 ResourceKey、强 ETag 和已知 MP4 文件长度。缓存键绑定资源摘要及 ETag/长度的摘要，隔离权限与实际字节版本；URL 签名和 headers 保留在内存，原生播放使用不可持久化的本地能力 URI。不同查询参数地址可复用同版本缓存，URL 到期和授权到期分别处理。新增 controller 适配器只查询/预取原生缓存，不初始化旧代理。

原生缓存单进程单路径所有者，固定 32 MiB LRU。每个 engine 最多 32 个源租约；预取最多一个运行、两个排队，每任务最多 256 KiB，按 64 KiB 单元提交。取消和释放只影响该租约的任务与后续读取，不删除其他租约的有效缓存。进程级 cache 对象保留到进程退出；跨 engine 使用同一实例，尚未做多 engine 压力验收。

源读取前后检查访问授权，HTTP 读取额外检查地址有效期。上游响应在供出首字节前验证强 ETag、identity 编码、MP4 MIME、Content-Length、Content-Range 起止与总长。错误响应不发布为缓存命中；取消/中断可留下已验证前缀，完整性按实际 span 覆盖判断。完整 200 只允许从 0 读取整个已知对象；区间预取和非零位置读取要求正确 206。

到期的已注册源通过 DataSource.open 返回错误，而不是在播放器创建 API 中直接抛错，确保上游 `video_player` 已取得播放器 ID 后可正常释放失败实例。原生租约不替代业务层对已经缓冲/解码内容的停播责任。

协议与使用见 [共享缓存接口说明](../packages/brighton_native_android/SHARED_CACHE.md)、[Dart 接口](../packages/brighton_native_android/lib/shared_cache.dart)、[原生实现](../packages/brighton_native_android/android/src/main/kotlin/dev/brighton/videoplayer/BrightonSharedCache.kt)。使用发布的 Media3 1.9.2；依据官方 [CacheDataSource 工厂](https://developer.android.com/reference/androidx/media3/datasource/cache/CacheDataSource.Factory) 与 [CacheWriter](https://developer.android.com/reference/androidx/media3/datasource/cache/CacheWriter) 契约。

## 实际运行与复核

Pixel 6 / Android API 35 / ARM64 无窗口模拟器，Texture 输出，软件 GPU。两个 8 秒 H.264/AAC MP4，分别为 faststart 和尾部 moov；每个 726,833 字节。开发机 loopback HTTP 经 adb reverse 连接；未扩大网络安全配置。每次集成测试使用独立资源命名空间，避免旧缓存伪装冷启动。预取复用发生在同进程内的不同源租约与播放器会话之间，不代表进程重启验收。

| 场景 | 本次结果 |
| --- | --- |
| 冷缓存增量读取 | 观察到原生渲染前 PTS 41.666ms 时，已验证播放上游读取为 106,496 / 726,833 字节，已提交缓存为 0；无需等整文件或整缓存写入完成 |
| faststart 预取后换地址/租约播放 | 预取实际读取 726,833 字节；播放累计读取缓存 825,022 字节，上游读取 0；服务端媒体请求 12 → 12 |
| 尾部 moov 预取后换地址/租约播放 | 同上；实际播放没有新增服务端请求 |
| 暂停 Seek | 两素材各 2000ms / 6000ms 原生位置和目标 PTS 观察均通过，随后两条素材均从缓存播放到结束且无错误；原始报告保留帧资源/会话/操作/目标身份 |
| 单租约取消/释放 | 被取消任务失败退出，另一租约的排队预取完成并取得至少 64 KiB 缓存 |
| 错误 ETag / Content-Range | 两类故障均拒绝，缓存覆盖和被接纳的上游体字节均为 0 |
| 权限/版本/到期 | 其他权限冷缓存；其他 ETag 版本冷缓存且错误版本被拒绝；原生过期源失败后播放器正常释放 |
| 演示页 | 预取、播放、暂停、跳到 75% 的原生位置为 6000ms；保持竖屏；连续两次返回只离开一次，先释放再恢复单播 |

复用用例将新租约的 requestExpiresAt 设为过去时间，而访问授权仍有效；完整命中可以读取已授权缓存，任何缺口都应在打开 HTTP 前失败。查询参数改变仅用于验证缓存身份与 URL 分离，不代表真实签名 CDN 的刷新接入。

[原始报告](playback-engine-batch9-android-native-cache.json) 由实际集成测试输出；[独立复核摘要](playback-engine-batch9-native-cache-summary.json) 校验资源身份、覆盖量、有效计数、服务端请求前后对照、逐项 Seek PTS 与证据等级、故障和释放结果。帧证据仍为 `video_frame_about_to_render`，不是屏幕显示确认。原生 uptime 与 Dart 计时未映射，未计算可见首帧延迟。

缓存读取为累计值，Seek 可重复读取同一区间，因此可大于文件长度；实际覆盖仍为 726,833 字节。上游体计数是被数据源接纳的有效媒体字节，不包含 HTTP 头、系统缓冲或无效响应中 HTTP 库内部丢弃的字节。故障时计数为 0 不表示服务端没有发送数据。预取使用 64 KiB 单元，服务端请求数和锁等待可能增加；本批未据此声称性能/流量总成本更优。

前台普通缺口可以增量供数；与预取竞争时，播放器可能等待当前 64 KiB hole 锁，未实现共享在途内存广播或完整优先级抢占。CacheWriter 取消是协作式，阻塞读取最多等待 5 秒读取超时；Dart 任务 20 秒到期会发出取消。

## 回归与构建

`bash tool/check.sh` 完整通过：主库 155 项 + Demo 47 项，共 **202 项 Flutter 单元/组件回归**；主库/Demo 静态分析、格式、15 项真实 HTTP 对照、29 项 Python 测试和 Swift 探针通过。Android native lint（无 baseline）与 14 项 JVM 测试通过，其中新增缓存策略测试 7 项。

6 项实际 Android 集成测试覆盖上述缓存/交互场景。另复跑此前 2 项默认后端共存及三路线帧检查，三路线位置与 PTS 各 30/30，原始输出和复核见 [回归原始报告](playback-engine-batch9-native-cache-frame-regression.json) 与 [回归摘要](playback-engine-batch9-native-cache-frame-regression-summary.json)。

Android ARM64 Profile 分别生成原生缓存开启版与默认关闭版，均使用 `--split-per-abi`。只含 arm64-v8a，签名为开发 debug keystore；源码构建号 2 被 ABI 分包编码为 APK versionCode 2002，versionName 为 0.1.1。开启包 AOT 引用共享缓存通道，关闭包不引用该通道。[产物路径、签名与 SHA256 清单](playback-engine-batch9-native-cache-artifacts.json) 保留实际源与报告指纹。Profile 包未安装物理手机。

本批未重新执行 iOS 原生 UI 运行；iOS 原生源码未改，既有 Swift 探针通过。旧 Gradle/AGP/Kotlin 升级提示保留，未使用跳过依赖校验参数。

## 复现

仓库根目录启动专用 loopback 测试服务：

```bash
bash tool/create_playback_fixtures.sh
python3 tool/serve_playback_fixtures.py --directory example/build/fixtures --manifest example/build/fixtures/native-cache-defines.json --port 18766 --native-cache-checks
```

另一个终端映射端口，在 example 运行：

```bash
adb reverse tcp:18766 tcp:18766
flutter test integration_test/android_shared_cache_test.dart -d <android-device-id> --dart-define-from-file=build/fixtures/native-cache-defines.json --dart-define=NATIVE_SHARED_CACHE=true --reporter expanded
flutter run --dart-define-from-file=build/fixtures/native-cache-defines.json --dart-define=NATIVE_SHARED_CACHE=true
```

从普通演示进入“原生共享缓存”。预取只是字节预算，不宣称可播或已解码。导出的统计不包含 URL、headers 和租约令牌。服务端故障/请求计数仅在 `--native-cache-checks` 下启用，并仅监听 loopback。集成测试完整报告输出前缀为 `BRIGHTON_NATIVE_CACHE_JSON=`；退出时 Flutter 会卸载测试包，应保留主机日志。

独立复核与构建：

```bash
python3 tool/summarize_native_cache_report.py docs/playback-engine-batch9-android-native-cache.json
# example 目录；默认包省略最后一个 define
flutter build apk --profile --split-per-abi --target-platform android-arm64 --dart-define-from-file=build/fixtures/native-cache-defines.json --dart-define=NATIVE_SHARED_CACHE=true
# example/android 目录
./gradlew :brighton_native_android:lintDebug :brighton_native_android:testDebugUnitTest --tests 'dev.brighton.videoplayer.Brighton*Test'
```

## 剩余任务

下一子批次推进 T22 的 iOS 区间供数/共享源与 preroll；T23 prepared-source/decoder 接管仍未实现。Android 原生缓存的磁盘损坏、持久隔离/崩溃恢复、自动错误回退、锁等待/优先级性能及多 engine 压力仍待验证。既有 Dart Feed 预取没有被静默改成原生通道，native Feed/预载调度接管还需独立接入。

至少 12 条业务 MP4、业务 A/B 页面、双端物理设备、可见目标画面、功耗/内存/长时滑动与发布门禁仍待验收。此前公网 Range 超时/回源结果没有撤销；本地 HTTP 与模拟器结果不能替代业务 CDN 或真机性能验收。
