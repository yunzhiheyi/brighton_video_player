# 第十一轮：Housebell 真实素材与竖屏整页滑动

日期：2026-11-29。本批完成 Android 真实素材滑动演示及已发现的播放中断修复；双端物理设备、业务 A/B 工程、七牛供应商归属与发布性能门禁继续保留。

## 素材已接入

用户在独立 Chrome 中完成网站验证后，从公开的 [Housebell 视频页](https://www.housebell.com/property/video) DOM 提取媒体，不调用私有 API。抓到 18 个候选，按采集目标校验并接入其中 15 条，其余 3 条未探测；15 条均通过真实 HTTPS 206、64 KiB MP4 文件头、长度和强 ETag 检查。ffprobe 确认 14 条 H.264、1 条 HEVC，包含横向、竖向、方形，体积约 0.87–90.35 MB。

本机配置为 `housebell-samples.local.json`；便于查看的地址清单为 `housebell-samples.local.urls.json`。两者按既有规则不入 Git。报告只记录资源指纹与必要元数据，见 [样本验证](playback-engine-batch11-housebell-samples-verification.json)。页面实际给出 Housebell/IPFS 网关，包括 `resources-cdn.housebell.cloud` 和 `housebell-brighton.mypinata.cloud`；响应头只观察到 Cloudflare，不能据此确认七牛存储/CDN 归属。

采集器修复了 JSON-LD 与 Nuxt 多脚本解析时，前一个对象释放后 Python id 被复用导致后续数据被跳过的问题；视频列表中的经纪人链接不再被当作无扩展名媒体。输出补全真实视频标题、封面、`contentLength`，原始 URL 的查询参数保持不变。

## 滑动与播放修复

- 原生页面改为整页竖向 PageView，视频 Texture 位于对应资源页内，画面随手指移动；相邻页使用封面，不额外创建播放器。浮层提供播放/暂停，菜单保留数据降级，顶部可复制记录；复制反馈不再遮挡播放或滑动区域。
- 以 `displayedEntry` 绑定当前候选/回滚纹理，避免把上一套画面放进下一套页面。失败会回到仍有效的上一套，释放失败先撤销对外视图，等待释放结束后才允许新播放器。
- 当前选择未完成时禁止预测预载；旧选择完成不能释放新选择的门控。稳定方向 120ms 后预载，当前缓冲不足时至多重试三次；暂停、后台、方向变化与关闭撤销预测。修复慢初始化被相邻预载打断的问题。
- Android 已停音的上一条在短视频完成、Flutter 补发完成 Seek 或旧输出退场时，不再撤销下一条独立有效的接管。新条自己的 Surface/目标/授权及焦点检查仍保留；回滚前仍检查旧条有效性。
- Android 起播与重缓冲均为 1 秒，最小/最大加载阈值为 1.5/5 秒，2 MiB 为软字节目标并优先满足时间阈值。真实高码率 HEVC 暴露出旧策略在不足半秒缓冲时达到字节目标而停载的问题。该策略可以超过 2 MiB，不是 decoder/GPU 或总内存硬上限。
- 已选视频循环播放。整个演示保持 portraitUp，横向视频等比显示；不旋转窗口、不裁切房源画面来填满屏幕。

## Android 真实运行

[原始 Profile 报告](playback-engine-batch11-housebell-android-profile.json) 与 [独立复核摘要](playback-engine-batch11-housebell-android-summary.json) 保留全部 15 条，**15 通过、0 失败、0 未运行**。每条核验至少 500ms 实际原生位置进度，随后再 arm 并观察匹配资源/操作与目标 PTS 的新 metadata 帧；**15/15 后续目标帧**通过。9 次观察到 L3 同 player/纹理接管，其余选中项按冷准备完成，未将冷路径计成 L3。

上滑、下滑、拖动尚未换页时纹理实际位移、至多两个原生 player、单一音频拥有者与返回前释放均通过。独立工具还拒绝删减分母、重复资源、微小进度、错误后续 PTS、冷路径冒充 L3、待机出声、敏感字段及可见画面升级声明。

API 35 ARM64 Pixel 6 模拟器，GPU host / Apple Metal，Profile 整个测试序列记录 **633 帧**，构建 P90 **0.971ms**，栅格 P90 **4.512ms**；构建超预算 1 帧，栅格超预算 6 帧。采集范围包含准备、播放检查、报告操作和滑动，不是纯滑动专测。早期 SwiftShader 运行与硬件渲染运行的环境不同，不能归因为代码提速比例，也不能代替真机功耗、长时性能或“零卡顿”验收。

`rendered_first_frame`、纹理挂载、后续 metadata PTS 保持各自证据等级；没有把它们写成系统最终显示、精确目标图像身份或声学音频排空。新帧请求的逻辑 `surfaceGeneration` 与原生 SurfaceProducer 的 generation 是不同维度。

## 回归与限制

标准回归共 **244 项 Flutter**（主库 158、Demo 86）、**16 项真实 HTTP**、**64 项 Python**；格式、双包静态分析与原有 Swift 帧探针、8 组区间契约、5 组保留纹理检查通过。Android 原生 Feed 用例包含新补的“旧完成 Seek 不撤销待接管新输出”检查。Android 原生 Feed **14 项**与 JVM **22 项**、无 baseline lint 均通过；最终结果与交付包指纹见 [产物记录](playback-engine-batch11-housebell-artifacts.json)。

iOS 本地可控素材 **10 项原生 Feed 回归**通过，包括整页上/下滑、纹理位移与释放。真实 Housebell 第一条冷启动仍失败：原生报告 `output_not_consumed`，当时位置为 0、冷帧采样为 0；其后 14 条未运行，完整失败分母见 [iOS 真实素材未通过记录](playback-engine-batch11-housebell-ios-failure.json)。放宽等待时间和改变系统等待策略均未解决，已撤回这些尝试，不据此放宽输出证据或宣称双端业务通过。该问题继续归 T22/T23；当前交付的真实素材演示为 Android。

## 复现

采集公开页面 HTML 后，在仓库根目录执行：

```bash
python3 tool/collect_housebell_samples.py --html /path/to/public-page.html --verify --count 15 --minimum 12
python3 tool/summarize_housebell_swipe_report.py docs/playback-engine-batch11-housebell-android-profile.json --samples docs/playback-engine-batch11-housebell-samples-verification.json
bash tool/check.sh
```

在 example 目录执行：

```bash
flutter run --profile --dart-define-from-file=../housebell-samples.local.json --dart-define=ANDROID_NATIVE_FEED=true --dart-define=DEMO_START_FEED=true
flutter drive --profile --no-dds --driver=test_driver/integration_driver.dart --target=integration_test/housebell_swipe_test.dart -d <android-device-id> --dart-define-from-file=../housebell-samples.local.json --dart-define=ANDROID_NATIVE_FEED=true --dart-define=DEMO_START_FEED=true --dart-define=PROFILE_FEED=true
```

`DEMO_START_FEED` 经过已有单播释放屏障，启动后直接进入滑动页。真实素材从 CDN 读取，无需本地 fixture 服务或 adb reverse。录屏与正常 main 入口 ARM64 Profile 包见产物记录；集成测试包不作为交付演示包。

正常 main 入口 Profile 包已安装到有窗口的 GPU host 模拟器，启动直接进入真实素材 Feed。已录制 22 秒上下滑动、反向与再次上滑，窗口截图为 1080×2400。见 [竖屏截图](../example/build/demo/brighton-housebell-swipe-portrait-preview.png)、[滑动录屏](../example/build/demo/brighton-housebell-swipe-portrait-preview.mp4)、[ARM64 Profile 安装包](../example/build/demo/brighton-player-housebell-swipe-portrait-arm64-profile-0.1.1.apk)。截图/录屏核对演示布局和交互，不作为特定目标 PTS 图像身份或精确首个可见帧延迟的证明。
