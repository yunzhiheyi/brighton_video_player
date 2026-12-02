# 第四十九批：Android 单播放器默认黑屏修复

日期：2026-12-01。只验证独立单播放器，不执行滑动集成测试。

## 原因与修复范围

第 48 批的黑屏能在原字节本地供数中复现，不能归因为公网 CDN。本批进一步使用普通 Flutter 入口运行最小画面探针，不使用 IntegrationTest binding，也不通过测试器反复 pump 或定时重建视频区域。

同一模拟器、相同 MP4 字节、相同播放区域下，依次检查 Brighton 显式 PlatformView、官方裸 VideoPlayer、官方 VideoPlayer 加同样的 FittedBox/ClipRect/RepaintBoundary、Brighton 显式 Texture，再重复两条 PlatformView。官方裸视图也黑，原生位置正常前进、buffering=false、无播放错误；所以 Brighton 的视图包装和网络都不是该黑屏复现的必要条件。

目前可以定位到 **当前 Android PlatformView/SurfaceView 渲染组合**，尚不能单凭模拟器区分 Flutter embedding、图形后端和设备驱动的最终责任。官方 `video_player_android` 2.13.0 自带 README 也不推荐 Android PlatformView，官方 `video_player` 2.14.1 默认使用 Texture。参见[官方说明](https://pub.dev/packages/video_player_android)；其中链接的[上游问题](https://github.com/flutter/flutter/issues/164899)描述视图层级异常，与本次黑屏不能直接认定为同一个缺陷。

原控制器会在调用者未设置 `viewType` 时强制 Android 走 PlatformView。本批仅恢复为 `viewType ?? VideoViewType.textureView`，与官方默认一致；显式 PlatformView 仍按调用者选择执行。没有修改官方 SDK、原生解码器、Surface 实现、缓存、缓冲水位、初始化/恢复超时、预载或 Feed 调度。

这属于默认渲染路径的兼容修复，不是声称已经修好上游 PlatformView。使用共享控制器且未显式指定 viewType 的调用者都采用新默认；可选原生 Feed 自有纹理与三槽策略没有修改。本批按用户要求不补做 Feed 手势验收。

## 对照方法

模拟器为 Pixel 5 / Android API 35 ARM64，图形参数 swiftshader，Debug。视频使用用户给定五条中的第 1 条原始字节，本地原字节服务只用于隔离网络，不冒充公网性能。

每个探针阶段持续播放八秒、暂停两秒。外部 adb 系统截图在开始播放后 1 / 3 / 5 / 7 秒与暂停后 0.5 秒采样；应用只打印阶段和原生位置，不用画面截图触发 Flutter 重绘。截取视频区域分析亮像素比例，并目视检查代表图片，不能用 position 前进替代画面证明。

探索基线中三种 PlatformView 均黑，Brighton Texture 有画面。初版主机截图脚本用 select 加文本缓冲读取日志，有一张后续默认 Texture 的“暂停”截图实际已进入下一条官方 PlatformView 阶段，图片标题能够确认；该黑图不能算 Texture 退化。初版日志和截图完整保留，探索轮不作为正式通过率统计。

主机脚本改用独立日志读取线程与队列，探针记录阶段时间戳，截图记录相对该阶段的实际时间。正式轮交替运行默认 Texture、官方裸 PlatformView、默认 Texture、Brighton 显式 PlatformView、官方带包装的 PlatformView、默认 Texture。只有截图时刻仍位于八秒播放或两秒暂停阶段内，才纳入该阶段统计。结果与公网控制回归见[本批完整数据](playback-engine-batch49-single-surface-results.json)，原始日志及系统截图归档在 `example/build/demo/batch49-evidence/`。不将系统截图采样称为精确首帧或物理屏幕验收。

| 正式交替对照 | 阶段数 | 系统截图 | 黑屏 |
| --- | --- | --- | --- |
| Brighton 默认 Texture | 3 | 15 | 0 |
| 官方裸 PlatformView | 1 | 5 | 5 |
| Brighton 显式 PlatformView | 1 | 5 | 5 |
| 官方带同样包装的 PlatformView | 1 | 5 | 5 |

30/30 截图的阶段时间均有效：播放最晚 7112ms、暂停最晚 506ms。每个阶段原生位置均实际前进至约八秒，暂停后保持。因默认输出选择恢复为 Texture 得到稳定画面收益，保留该修复；不追加全局重绘、隐式重试、改缓冲水位或修改 Surface 的补丁。

## 回归及限制

新增 Android 默认 Texture、iOS 默认 Texture、Android 显式 PlatformView 三项 API 选择回归。原实现的 Android 默认断言失败；修复后单播放器相关根包 46 项全部通过。根包与示例静态分析通过。

公网回归使用 `SINGLE_DEFAULT_VIEW=true`，记录工厂实际收到的 viewType，避免测试仍显式写 Texture 而漏测产品默认值。原五条素材的官方与可选原生缓存各 **5/5** 通过；覆盖完整播放、暂停/连续定位、最新控制意图、竖屏全屏返回、EOF 重播、关闭重开。20 个已记录旧原生 ID 关闭后均不可查询，关闭前均先有查询成功的正对照。

官方路径初始化 2165–5310ms、首个非黑视频图层 2310–5430ms；原生缓存初始化 758–2985ms、视频图层 923–3155ms。视频图层观测不保证当时已被用户看见，CDN 冷缓存和系统缓存未受控，本轮数字不能拿来宣称首帧加速。此次没有复现原生公网 15 秒停滞，不用今天的通过覆盖第 48 批原失败。

第 48 批 Android 原生公网约 15 秒不前进、慢定位是独立问题，没有因本次渲染修复而自动关闭。没有测量真机、新加坡出口、音频硬件与长期 GPU/解码器泄漏；也没有声称加速公网初始化。

104 个本批开始时已存在的核心源码/配置中，仅 `lib/src/controller.dart` 的默认输出选择与说明改变，其余 103 个保持原指纹。Android 普通单播放器构建 2027 使用 `lib/main.dart` 和五个公网 URL，验证内核不含本批探针或集成测试入口；原 Feed 构建 2025 及 iOS 单播放器构建 2026 保留。

普通 Demo 公网截图中，7 秒时仍为 initialized=false 的加载状态，10 / 13 秒已有不同视频画面且 initialized / playing 为 true。该初始化等待完整保留，不把“修复播放中黑屏”写成“缩短公网起播等待”；截图确认竖屏。

## 复现入口

在 `example` 目录正常启动探针（不是 `flutter test`）：

```bash
flutter run -d emulator-5554 --debug \
  -t integration_test/single_surface_probe.dart \
  --dart-define=SURFACE_URL=http://127.0.0.1:18849/01.mp4
```

原字节服务沿用 `tool/serve_feed_soak_fixture.py`，Android 映射 `adb reverse tcp:18849 tcp:18849`。探针输出 `BRIGHTON_SURFACE`，可用 `SURFACE_MODES` 指定 `official_bare,official_fitted,brighton_platform,brighton_texture,brighton_default` 的任意顺序。普通单播放器公网演示另行构建，诊断探针不作为普通演示包。
