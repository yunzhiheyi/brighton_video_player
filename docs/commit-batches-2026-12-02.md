# 2026-12-02 分批提交记录

目标仓库：`/Users/hejun/Desktop/workspace/brighton_video_player/brighton_video_player`，分支 `main`。本次整理已有工作区改动，按模块提交；没有推送或发布。

| 批次 | 提交 | 内容 |
| --- | --- | --- |
| 1 | `6f9f4ed` | feat(core): 完善播放恢复、竖屏 Feed 与缓存引擎 |
| 2 | `a4111cb` | feat(android): 接入 Media3 共享缓存与原生 Feed 后端 |
| 3 | `2d94009` | feat(ios): 接入 AVFoundation 范围缓存与原生 Feed 后端 |
| 4 | `aa498f1` | feat(example): 补齐双端原生 Feed 演示与集成回归 |
| 5 | `0753be6` | test(tool): 补齐 HTTP、原生缓存及播放报告验证工具 |
| 6 | 本文档所在提交 | 使用说明、变更日志、历史批次诊断与优化保留/撤回证据 |

每个代码提交均包含独立标题、改动说明和验证范围，可用 `git log -6 --format=full` 查阅。原生包同时提交上游许可证、版本与源码指纹，构建缓存及本地样本仍按现有忽略规则处理。

## 提交前检查

- `bash tool/check.sh`：退出码 0。
- 根包和示例静态分析均无问题；Dart 格式检查通过。
- 根包 Flutter 测试：294 项通过。
- 示例 Flutter 测试：139 项通过。
- HTTP 协议/网关检查：16 项通过，0 失败。
- Python 工具测试：111 项通过。
- Swift 帧探测、范围策略、磁盘缓存、优先级与准备纹理辅助检查通过。
- Android `compileDebugKotlin` 与 `testDebugUnitTest`：构建成功，3 个套件共 22 项测试通过。

历史文档的测试数字保留当时口径，不改写为本次重新执行的结果。旧设备或公网记录不作为本次新的运行证据。本次整理提交没有安装应用、操作手机、启动对抗性检查或补跑整个真机矩阵。TLS 握手连接取消仍属于未解决问题，无收益候选未合入生产实现。

提交前只清理了新增生成 Swift 文件中 3 处行尾空白和末尾空行，没有改变其逻辑；其余源代码来自已有工作区。

诊断 CSV 保留原 CRLF，撤回候选的 unified diff 保留有效上下文空白；`.gitattributes` 为原始证据及 Markdown 双空格换行设置了对应空白规则，不重写证据内容。
