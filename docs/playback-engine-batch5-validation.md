# 第五轮：正式依赖与真实 HTTP 验证

日期：2026-11-28。T02、T11 已通过；实验 Range 路线继续显式选择，真实 CDN、Android/iOS 播放和首帧性能仍需验收。

## 验证结果

| 检查 | 本轮结果 |
| --- | --- |
| 正式依赖 | 主库和 example 正常 pub get 成功；没有 pubspec_overrides.yaml，没有第三方源码覆盖或版本降级 |
| 主库标准 flutter test | 135 项通过 |
| Demo 标准 flutter test | 14 项通过，含 Feed 手势、生命周期、切换和释放失败 |
| 真实 HTTP | 15 项通过；使用真实 localhost socket、DartIoRangeTransport 和 HttpClient |
| 公开 MP4 样本 | 11 个不同媒体地址，真实 HTTPS 的 206、范围、实际长度、ftyp 检查全部通过，每条最多读取 64 KiB，均取得强 ETag |
| Python 采集器 | 10 项通过，包含新增的站点验证页识别、连接失败分类与保留已有样本配置 |
| 静态检查 | 主库和 Demo 的 flutter analyze 通过；dart analyze 也通过 |
| 格式 | 38 个 Dart 文件，0 个格式差异；git diff --check 通过 |
| iOS 配置 | Podfile、三个 Xcode build configurations 与 App framework 的最低版本统一为 15.0；Ruby 语法和 plist/pbxproj 格式检查通过，尚未完成 iOS 编译/安装 |
| Android 编译与产物 | ARM64 Profile APK 构建成功；apksigner、清单、架构、运行库与编入的 11 个样本地址检查通过；未安装真机 |

使用 Flutter 3.47.5 / Dart 3.13.4，在独立源码副本中验证。此次运行使用 Flutter SDK 自带的标准测试器，未使用前四轮的无端口进程执行器。主库和 Demo 的 149 项是同一组既有回归的正式依赖复跑，不能视为新增 149 项用例。

正式解析的主要依赖如下；包归档由 pub 下载与校验，发布源为当前环境配置的 pub.flutter-io.cn：

| 包 | 版本 |
| --- | --- |
| audio_video_progress_bar | 2.0.3 |
| flutter_video_caching | 1.1.6 |
| video_player | 2.14.1 |
| video_player_android | 2.13.0 |
| video_player_avfoundation | 2.12.5 |
| cronet_http | 1.10.2 |
| cupertino_http | 3.1.1 |

本次正式包的 native 声明要求 Android API 24+、iOS 15+（分别见 video_player_android 的 build.gradle.kts 和 video_player_avfoundation 的 podspec）。Demo 原先的 iOS 13 配置会与解析出的 AVFoundation 2.12.5 冲突，因此同步为 15.0；这不是对 iOS 13/14 的兼容承诺。较低系统的业务工程需先验证其他兼容组合，不能直接照搬 Demo 的最低系统设置。

静态检查初次运行时，Flutter 启动的 Dart 子进程尝试写入受限的用户遥测日志而退出；在隔离验证环境设置 CI=true、FLUTTER_SUPPRESS_ANALYTICS=true、DASH__SUPPRESS_ANALYTICS=true 后，主库与 Demo 的 flutter analyze 均通过。未修改业务代码或用户目录权限来绕过这一问题。

## 真实 HTTP 修正与覆盖

首轮真实运行的前五项协议检查通过，慢响应检查超时。原因是测试源的 HttpResponse 默认输出缓冲仍开启；先写入的两个字节没有按测试预期独立交付。测试源关闭 bufferOutput 后，15 项全部通过，生产 loader/proxy 未为此修改。

覆盖：非零起点 206；零起点 Range 被忽略后的有界前缀；非零起点被忽略时拒绝错位数据；416；ETag 变化；源响应尾部到达前交付首字节；慢响应完整顺序；共享请求的单租约取消；最后一个租约取消待响应头请求；代理精确 Range、suffix 和 HEAD；代理增量首字节及完整顺序；已撤销路由返回 404。

以上是本地可控 HTTP 源的媒体体证据，既不代表 Housebell/七牛 CDN 已验收，也不代表原生解码器首帧或准确目标帧。

## 样本采集与设备状态

新增 [public-mp4-smoke.json](../example/samples/public-mp4-smoke.json)，包含 Google Cast 官方 media.js 的 9 条资源，以及已发布 video_player 2.14.1 官方示例中的 bee/butterfly。来源、Google Cast 源文件 blob、响应长度、ETag 与检查结果记录在 [公开样本快照](public-mp4-smoke-verification.json)。未复制媒体文件，未把公开功能样本写成 Housebell/七牛资源；T25/F07 的真实业务样本门槛保持未通过。该快照中的 HTTP 字节和耗时也不代表原生播放或首帧。

| 项目 | 本轮观察 |
| --- | --- |
| localhost 与代理 | 可以监听 localhost，并可连接当前执行环境代理；前四轮 EPERM 结论仅保留为历史记录 |
| HTTPS 依赖站点 | pub 元数据、正式包、Flutter Android 引擎产物可下载；直连 DNS 仍不可用 |
| Housebell | 原始列表 HTML 返回 HTTP 403，cf-mitigated=challenge；搜索读取的列表文本没有可验证的原始媒体地址 |
| 采集器 | 失败时写入 collectionStatus/failure/httpStatus，不记录异常原文、Cookie 或私密头；保留已有可用样本配置；不绕过站点验证 |
| Android 设备服务 | ADB 37.0.1 普通启动、独立端口前台启动、关闭 libusb 的启动均因 libunwind compact unwind 错误退出 134；尚未进入设备枚举，不能判定手机未连接或授权有误 |
| iOS 设备服务 | devicectl list devices 在 8 秒上限内未完成；没有获得可用设备结果 |
| Android Profile 构建 | 已产出 ARM64 Profile APK，包含 11 条公开功能样本；仅有构建与包结构证据，没有安装或真实播放证据 |

Android 构建首次发现 Java 25.0.3 与 Gradle 8.13 不兼容；补充了经官方 SHA256 校验的 Temurin JDK 17，配置限于隔离环境。Gradle 的代理也限于隔离缓存，来自当次执行环境，不向项目提交个人代理地址。随后真实编译确认 Flutter 3.47 的 Gradle 硬性下限为 8.14；Demo Wrapper 已更新至 8.14.4-bin 并加入官方 distributionSha256Sum，保持 AGP 8.11.1 / Kotlin 2.2.21 与 Java 17 的组合。Android Demo 显式 minSdk=24，并保留当前 AGP 8 使用的 Kotlin 插件和旧 DSL；不使用跳过依赖校验的开关。Java/Gradle 兼容范围可核对 [Gradle 官方矩阵](https://docs.gradle.org/current/userguide/compatibility.html)。

Kotlin 守护编译首次因用户目录写权限失败；隔离 Gradle 设置改用进程内编译，并关闭受限环境下的文件系统监视。环境代理端口按每次执行的当前配置传入，未修改系统代理、系统 Java 或项目 SDK 路径。

## Android 测试包

本轮本机产物为 `example/build/demo/brighton-player-public-smoke-arm64-profile.apk`，29,308,050 字节，版本 0.1.0，versionCode=2001，包名 `com.example.brighton_video_player_example`，Android API 24+、target API 36。build 目录不随 Git 发布，可在正常 JDK 17 环境、example 目录重新构建：

```bash
flutter pub get
flutter build apk --profile --target-platform android-arm64 --split-per-abi --dart-define-from-file=samples/public-mp4-smoke.json
```

Profile 包使用开发测试签名。检查确认 APK 仅包含 arm64-v8a，存在 libapp.so、libflutter.so、libdartjni.so；11 个配置地址均可在实际 AOT 产物中确认，避免只验证配置文件却遗漏编入。JNI 依赖在普通 APK 中带有其他 ABI 的辅助库，最终使用标准按 ABI 拆包参数排除这些条目，没有把项目永久限制为单一架构。

apksigner 校验退出 0；aapt 检查清单与架构退出 0。SHA256 为 `43a9d5ff28ce151d7ded04b9d1c5620c441b3400cb127d866a026f12685cd650`，机器可读记录见 [产物清单](playback-engine-batch5-artifact.json)。不能将签名、编译和包结构检查视为真机解码、音频、首帧或准确 Seek 已通过。

## 后续门禁

当前仍待完成至少 12 条真实 MP4 的采集验证、Android/iOS 安装播放、真实输出与 Seek/前后台测量、业务 A/B 接入，以及原生增强、HLS/其他格式和发布灰度。T12/T15/T16/T19/T25 不因本轮自动验证通过而勾选。

复跑入口：`./tool/check.sh`。样本采集与操作步骤见 [Demo 说明](../example/README.md)，完整进度见 [任务清单](playback-engine-tasks.md)。前四轮记录保持原样，作为当时环境与替代验证方式的历史证据。
