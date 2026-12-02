# 第九轮前置：公网失败分类与构建复核

日期：2026-11-28。这里只完成原生增强前的诊断准备，T21/T22 共享源、原生首帧/目标帧接入仍待实现。

## 新增诊断

RangeLoadEvent 增加可空 failure 固定枚举：取消、超时、授权/请求过期、版本变化、Range 不支持/越界、协议、传输。transport 是未被其他类别识别的上游/加载异常，不单独证明网络故障。记录不包含异常原文、地址或令牌。RangeLoadDiagnostics 按固定枚举累计计数，不保存资源明细或无限增长的事件列表；Feed 导出新增 rangeDiagnostics。

统计 scope 明确为共享 loader 在整个 Feed 页面存续期间观测到的事件，包含附着前已开始但此后才发出的事件；跨路线累计，不是某一轮/某一路线独占的请求成本。关闭订阅后的事件不再计数。9 项新增回归覆盖失败分类、万条事件的固定大小聚合、关闭订阅和敏感文本不进入报告。

## 公网复测

[本轮原始报告](playback-engine-batch9-ios-range.json)：Range 所选路线计划 55 项，8 项通过、1 项超时、46 项未执行；全部已执行项实际为 direct，最终释放成功。未变更默认 3 秒代理初始化和 12 秒操作检查门槛。

页面范围内有 13 个 requestStarted、11 个 headersReceived/upstreamFirstByte；12 个 cancelled、0 个 failed，没有观察到协议、版本变化或传输错误。至少部分远端请求确实取得头和媒体字节，不能将问题简单归为完全无法联网或资源版本变化。单播控制器事件显示代理阶段约 3 秒后进入 fallback；这与代理初始化门槛一致，但尚不能由聚合计数证明每次取消的具体原因，也不能证明帧输出瓶颈。下一步需要按操作关联原生准备与区间供数时序，再做窗口/预算对照，不自动放宽门槛或切默认路线。

## 验证与剩余项

主库 144 项、Demo 30 项标准 Flutter 测试通过，共 174 项；两处 flutter analyze 通过，42 个 Dart 文件格式无差异；15 项真实 HTTP 对照及 15 项 Python 测试通过。最新 iOS Simulator 标准 Debug 构建成功、安装和运行成功。

最新 Android ARM64 Profile 构建成功（27.5 秒），仅包含 arm64-v8a，开发签名 v2 校验通过；尚未安装真机。文件大小、SHA256 和验证标志见 [本轮产物清单](playback-engine-batch9-artifacts.json)。Gradle/AGP/Kotlin 仍是当前能成功构建的版本，Flutter 输出后续最低版本升级提示；兼容升级归 T28，未使用跳过依赖校验参数。已有公开样本三路线报告与本地媒体三路线报告均保留。

设备复查：官方 ADB 37.0.3 的 5038 服务可启动，但设备列表为空；devicectl 可查询，物理 iPhone 状态 unavailable，当前仅 Simulator connected。Housebell 采集仍为 Cloudflare challenge，无至少 12 条真实业务资源或业务 A/B 工程。

执行了 dart pub publish --dry-run，未发布。检查返回 65：工作区未提交、顶层 docs 应命名为 doc 两项警告。当前沿用既有 docs 路径以保留文档引用；实际发版前统一处理。兼容下限、真机性能、真实业务资源、HLS、原生 L3 及灰度门禁不因此通过。
