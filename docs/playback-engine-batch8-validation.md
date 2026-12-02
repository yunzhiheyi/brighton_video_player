# 第八轮：单播交接与可控媒体验证

日期：2026-11-28。

## 已实现

单播 Demo 的样本/路线/重新进入操作先移除旧视频输出，等待 endOfFrame 和 controller.close，释放完成后才创建新播放器；释放失败或 15 秒超时后禁止继续接管，迟到完成不恢复播放。进入 Feed 的释放同样增加时间上限。销毁页面后迟到释放不得创建播放器。

新增 4 项回归覆盖等待释放、释放失败、超时迟到和页面销毁；原样本/路线切换用例保留。主库 135 项、Demo 30 项标准 Flutter 测试通过，共 165 项；15 项真实 HTTP 检查通过。报告工具 5 项加采集器 10 项，共 15 项 Python 测试通过。

## 本地媒体对照

提供 `tool/serve_playback_fixtures.py`，仅监听 127.0.0.1；加载指定目录 MP4、生成内容 SHA256 强 ETag 和 Flutter 样本配置，处理有限 Range、suffix、HEAD、416 和 If-Range 不匹配返回全量。用于可控源的功能验证，不作为公网或七牛收益证据。

本轮使用 ffmpeg 生成 8 秒、320×180、24fps、H.264/AAC 的测试图和音频，分别保留 faststart 与尾部 moov 版本。文件及生成的配置置于 example/build/fixtures，不提交媒体二进制。

可用 `bash tool/create_playback_fixtures.sh` 重新生成素材，已检查两份文件的 moov/mdat 顺序以及 HEAD、206、suffix、If-Range、416 响应。

运行方式：

```bash
python3 tool/serve_playback_fixtures.py --directory example/build/fixtures --manifest example/build/fixtures/defines.json
# 另一个终端进入 example
flutter run --debug --dart-define-from-file=build/fixtures/defines.json
```

仅适用于同机 iOS 模拟器，真机的 127.0.0.1 不指向开发机。三路线各 10/10 项通过，共 30 项原生位置检查；Range 全部报告实际 proxy，无回源。Direct、Legacy、Range 的最终释放均成功。报告依次见 [Direct](playback-engine-batch8-local-direct.json)、[Legacy](playback-engine-batch8-local-legacy.json)、[Range](playback-engine-batch8-local-range.json) 及 [复核摘要](playback-engine-batch8-local-summary.json)。

测试保留缓存；P50/P95 仅是 ready 耗时，不用于声明冷启动或公网提速。Range 观测到 256 KiB 已跟踪缓存消费，但当轮预取体字节为 0，不能据此声称实际节省了网络流量。本轮未验收可见首帧/目标帧或真机性能。

标准 `flutter build ios --simulator --debug` 成功、安装启动成功，无需之前的两阶段工程构建；在本机权限放开后，该标准构建阻碍已解除。
