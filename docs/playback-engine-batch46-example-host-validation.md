# 第四十六批：插件示例页面接入与模拟器验收

日期：2026-12-01。按用户最新要求，本批先完成插件示例，在模拟器测试；不修改另一个 Housebell Flutter 工程，不等待真机。

## 本批改动

- `NativeFeedDemoPage` 及双端包装页接受外部 `loadPage`，保持原来的公开分页协议；未传入时继续演示本地元数据分页。外部数据的页码总数按实际已加载列表计算。
- 示例 Navigator 注册 `RouteObserver<PageRoute<dynamic>>`，页面订阅同一实例。被详情类页面覆盖时暂停并取消预载，返回保持暂停，点击信息层播放按钮才继续。嵌套 Navigator 可传入自己的观察器。
- 保留原有退出释放屏障。新增测试覆盖等待释放、重复返回及释放失败，防止把 Dart 页面退出当成原生释放完成。
- 新增同一套双端原生页面验收脚本。核心 `lib/` 和 `packages/` 的 104 个既有源码文件与本批开始指纹一致；未改变三槽、水位、缓存、抢占和超时策略。

## 验收方法

实际运行 `NativeFeedDemoPage`、Navigator、Flutter 信息层与双端原生适配器。视频使用最终五个原始公网 URL（四份不同文件），配置来自 `example/build/demo/batch35-cdn-demo.json`，没有添加随机 URL 参数或触发 CDN 预取。

元数据由应用内 `HttpServer` 经真实 HTTP 返回：首屏 5 条、下一页失败一次后追加到 7 条；第一次触底空结果、第二次追加第 8 条；刷新先失败再成功；退出时故意挂起旧分页，再重新进入并释放迟到响应。素材循环使用五个 URL，八个元数据项不代表八份不同视频。此测试服务不是 Housebell 业务接口。

每个播放阶段校验资源摘要与目标 PTS：iOS 记录纹理缓冲提供回执，Android 记录渲染前视频帧回调；两者均不冒充屏幕最终显示时间。暂停活播放器的原生探针作为正对照，刷新和退出后直接用保存的旧原生 player ID 再调用探针，确认旧播放器已不可用，避免只验证已销毁的 Dart 包装层。

| 验收项 | 断言 |
| --- | --- |
| 路由遮挡及返回 | 真实原生时钟暂停；返回保持暂停；点击 Flutter 按钮后时钟和目标帧继续 |
| 连续快滑、反向滑动 | 选中目标与显示资源一致，最多三个原生播放器，活动项独占声音授权 |
| 分页错误及重试 | 可见错误入口重试真实 HTTP，追加保留同一活动播放器 |
| 最后一条继续上滑 | 空结果保留播放器；再次有新数据追加；显示 `8 / 8` |
| 刷新错误及成功 | 失败保留列表和播放器；成功重建会话并保留暂停意图，旧原生 ID 不可用 |
| 退出及重新进入 | 取消在途元数据请求；旧原生 ID 不可用；旧响应不污染新首屏 |
| 方向 | 物理画布高大于宽；普通 Housebell 演示保持竖屏上下滑动 |

## 执行记录

示例 Flutter 测试 **128/128** 通过，其中本批新增 5 项；根包与示例静态分析均无问题。冻结的核心没有重新调参，上一批撤回的 1–3 数据窗口候选没有重新启用。

iOS 使用 iPhone 18 Pro / iOS 27.0 模拟器 `BrightonCache18`。正式页面流程通过，7 个播放阶段均收到匹配的目标帧证据；刷新 4 次（含两次进入的首屏）、分页 3 次、末页检查 2 次，退出取消 1 个在途元数据请求。测试只断言暂停时钟与各阶段后续帧，不统计首帧延迟分布或长时卡顿率。

Android 使用 API 35 Google APIs ARM64 / Pixel 5 配置，软件图形后端。完整流程通过，7 个播放阶段均取得匹配帧证据；同样完成 4 次刷新、3 次分页、2 次末页检查及 1 次在途元数据取消。两端均验证刷新和退出后的旧原生播放器不可用。详细结果见[结果 JSON](playback-engine-batch46-example-host-results.json)。

失败尝试完整保留：iOS 最初脚本在路由退场/滚动结束前点按钮，另有测试服务把携带尾部检查提示的分页重试误当成空末页；尾部追加响应也可能在持续手势中直接滑入新增页，不能强制要求仍停在原页。修正脚本和测试数据语义后通过，没有据此修改播放器。Android 首轮第二次刷新未触发，脚本当时没有等待上一轮 RefreshIndicator 的完成动画收起；补齐该交互等待后复测。最终是否通过以结果 JSON 和原始日志为准。

Android 启动时磁盘不足，默认数据分区需要约 7.4GB 可用空间。没有删除旧模拟器或用户数据；只为本批新建 AVD，使用现有 API 35 镜像和本批创建的 2GiB 数据镜像启动。没有下载新系统镜像。

## 复现

在 `example` 目录执行（设备 ID 替换为实际模拟器）：

```bash
flutter test test/native_feed_page_integration_test.dart --no-pub
flutter test integration_test/feed_host_page_test.dart \
  -d F298336D-1F14-4A41-8373-C21F0A8BBD0B --no-pub --no-uninstall \
  --dart-define-from-file=build/demo/batch35-cdn-demo.json -r expanded
flutter test integration_test/feed_host_page_test.dart \
  -d emulator-5554 --no-pub --no-uninstall \
  --dart-define-from-file=build/demo/batch35-cdn-demo.json -r expanded
```

测试输出标记为 `BRIGHTON_HOST_PAGE_JSON`。原始失败日志和普通演示包指纹见[交付清单](playback-engine-batch46-artifacts.json)。

## 交付及剩余边界

普通演示构建号为 **2025**，使用五个公网样本并直接进入原生 Feed。iOS Simulator ZIP 和 Android ARM64 Debug APK 位于 `example/build/demo/`，测试程序与普通演示分别构建；不会把测试服务作为普通演示的业务数据接口。

本批验收范围是模拟器上的示例页面边界。真实业务 API、实际 Flutter 信息层内容、双端真机画面/音频/资源占用、长时弱网和新加坡出口完整正文验收仍未完成。通过这些流程不证明所有冷源毫秒起播，也不关闭历史公网供数长等待。
