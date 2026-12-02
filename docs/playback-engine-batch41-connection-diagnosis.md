# 第四十一批：连接与反向供数定位

日期：2026-11-30，Asia/Shanghai。

**本批没有保留播放器修改。反向滑回的两次中途停表，主要等待已定位在 HTTP 请求发出后、响应到来前；“快滑后新建连接”没有稳定收益，本轮对照反而更慢。第四十批连续无响应超时仍是未解决项，不能写成已修复。**

本次增加独立的 iOS URLSession 诊断工具与测试记录，没有改三槽、解码、缓冲水位、超时或重试策略，没有新增 CDN 预取。普通 Housebell 演示继续使用构建 2022，保持竖屏上下滑动入口。

## 反向滑回为什么首帧快，之后还会停

重新对齐第四十批原始传输记录、选中时间及停表事件：

| 反向滑回第 1 条 | 100ms 手势间隔组 | 250ms 手势间隔组 |
| --- | --- | --- |
| 松手至首帧 | 102ms | 132ms |
| 后续缺失区间 | `524288–1572863` | `655360–1703935` |
| 松手至该区间请求启动 | 6.4ms | 10.3ms |
| 松手至响应头 | 4536ms | 5148ms |
| HTTP 发出至响应头，原生 metrics | 4528ms | 5136ms |
| 实际中途停表 | 2602ms | 2598ms |

两条请求均为 HTTP/2 复用连接、206、Hit。请求没有在插件选择队列中积压数秒；后续数据迟到，原有缓冲耗尽，停表保护生效，收到足够数据后恢复。最后手势前的 728567 / 859639B 是整个资源的缓存总量，包含尾部，不能视为连续可播放的片头长度，更不能等同于完整预解码命中。

这两次记录没有证据支持修改选择抢占或解码逻辑来消除同等长度的等待。响应标记 Hit，也不能据此继续全部归因于七牛 MISS 回源；请求至响应之间仍可能包含传输、连接和服务端处理，当前日志不能进一步确定责任方。

## 独立原生对照

在同一 iOS 27.0 模拟器运行独立命令行程序，只使用 Foundation URLSession，**不加载 Flutter、AVPlayer、插件或解码器**。使用与生产相同的 ephemeral 配置、每主机最多两个连接、请求空闲超时 8 秒及资源上限 15 秒。URL 保持原样，系统 TLS 验证保持开启，使用 Range、If-Match 和 identity 编码。

输入为既定五个地址、四份不同文件。片头完整读 1MiB，尾段完整读至 EOF；每次校验 206、精确 Content-Range、ETag、实际字节数和参考文件 SHA-256。另单独读取上表两个中间区间。响应、连接复用、远端 IP、建连和请求至响应时间均保存在结构化数据中。

### 正常读取：共享连接与每条素材新建会话

执行顺序为共享 / 新建 / 新建 / 共享，每组五条素材，每条同时读取片头和尾部，共 40 次完整读取。

| 指标 | 共享会话 | 每条素材新建会话 |
| --- | --- | --- |
| 完整校验 | 20/20 | 20/20 |
| 请求创建至响应头中位数 | 929ms | 2571ms |
| 请求创建至完整正文中位数 | 2946ms | 4614ms |
| metrics 显示的新连接数 | 1 | 10 |

这是等量片头/尾读的 HTTP 指标，**不是视频首帧**。新建会话组的头尾请求仍可在组内复用一个新连接；本表没有把每个 stream 当成独立连接。当前结果不支持正常路径频繁重建连接。

### 连续取消旧请求后再停住

先执行两轮快速取消：前三条素材各发出头尾请求，约 100ms 后取消，随后在原会话读取第 5 条。12 次取消均按预期返回 cancelled；4 次完整读取有效。第二轮第 5 条片头等待响应约 **6490ms**，metrics 中请求至响应约 6489ms，随后完整正文校验成功。尾段响应约在 7913ms 到达。

这说明同量级的长等待可以在没有解码和页面切换的独立取数阶段发生；它不证明第四十批每次失败都由同一原因造成。

随后进行两组 ABBA 对照，共八次停靠。先完整读取第 5 条建立连接；每次停靠前，都在原会话对前三条执行同样的 100ms 头尾取消，再选择复用原会话，或给选中项另建会话。旧任务完成取消后才开始选中项读取，两组没有人为增加排队延迟。

| 策略 | 四次停靠的头尾正文全部完成时间 | 完整校验 |
| --- | --- | --- |
| 复用原会话 | 1696 / 880 / 1252 / 1299ms | 8/8 HTTP 请求 |
| 选中项另建会话 | 5443 / 4076 / 6065 / 5262ms | 8/8 HTTP 请求 |

该对照的新会话只服务选中项，原会话保留供之后的取消序列使用。四次另建均比本轮四次复用更慢，没有显示可重复的恢复收益，因此不把这一策略接入播放器。公网变化和缓存状态没有被完全控制，样本也有限；以上结果只支持本批不采用该修改，不是所有网络情况下的永久结论。

### 实际反向区间的补测

两个中间区间按共享 / 新建 / 新建 / 共享执行，共 8 次完整 1MiB 读取，全部校验通过。它们的 metrics 请求至响应约 230–533ms，未重现原 4.5–5.1 秒等待。新连接建立还需约 1.21–2.29 秒；原连接复用时不承担这次建立开销。

同一字节区间可以正常快速返回，且原记录与本轮均为 Hit。这支持继续区分偶发链路等待和固定文件/代码问题，而不根据一次慢请求强制改播放器。

## 覆盖范围与未解决项

合计 130 次 HTTP attempt：70 次完整读取均校验通过，60 次人为取消符合预期，没有非预期传输失败。70 个完成响应均为 HTTP/2、Hit，metrics 记录的远端 IP 均为 `148.153.188.147`。相同 IP 不保证同一物理缓存实例。应用回调实际接收正文合计 48192385B，约 45.96MiB，不含协议开销、取消后未交付字节和普通演示流量，不能当账单总流量。

**本轮没有复现第四十批的“8 秒无响应头、多个素材连续失败”。** 正常读取和取消后读取成功不能将该问题关闭，也不能证明“在确切无响应超时后换会话”一定无效。本批只否定了现有样本下正常读取或快滑取消后主动换会话的收益，未修改超时后的恢复代码。

当前测试机出口未认证为新加坡。本批没有做新加坡完整正文、真机、人工限速弱网或新的完整 Feed 手势验收；不能把 HTTP 完成时间冒充起播等待，也不能将 70 次 HTTP 成功写成 70 次 iOS 冷起播成功。第 40 批的五次冷起播失败和两次中途停表记录仍保留。

本批到此停止连接策略修改。若再次出现连续无响应，应在同一故障窗口比较旧会话与独立新会话、记录实际节点与响应，再决定是否需要只针对异常连接的恢复修复；现在没有足够证据保留这种代码改动。

## 原生检查与演示

`tool/check_ios_range_priority.py` 使用实际 RangeStore、区间策略和磁盘缓存运行通过。覆盖当前项抢占可选续传、近端重叠读取、已停用所有者不续传、共享所有权、尾读让路及有界传输记录。本轮急读约 6.6ms，可选续传优先让路与停用后供数稳定断言通过。这是本机原生 HTTP/1.1 检查，不冒充公网 HTTP/2 超时恢复验收。

本批快照的 108 个生产源文件指纹未变，沿用第 40 批的 102 个文件也逐一保持不变。没有重建或替换普通演示，确认已安装构建号 2022；重新打开后截图为 1206×2622，Housebell 第 1 条竖屏播放。完整上下滑动流程代码保留，本批没有重跑全部手势路线。

[完整数据](playback-engine-batch41-connection-results.json)保留每一次请求，包括取消和较慢的结果。[文件与验证清单](playback-engine-batch41-artifacts.json)记录工具、原始日志和截图指纹。

## 复现方式

在仓库根目录从结果文件提取输入，再编译运行独立探针。要求已启动的 arm64 iOS 模拟器；测试会实际下载公网正文，不会提交 CDN 预取或修改播放器。

```sh
python3 - <<'PY'
import json
from pathlib import Path
data = json.loads(Path('docs/playback-engine-batch41-connection-results.json').read_text())
Path('/private/tmp/brighton-connection-inputs.json').write_text(json.dumps(data['inputs']))
Path('/private/tmp/brighton-reverse-inputs.json').write_text(json.dumps(data['reverseInputs']))
PY
xcrun swiftc -parse-as-library -swift-version 5 \
  -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
  -target arm64-apple-ios27.0-simulator \
  tool/probe_ios_urlsession.swift -o /private/tmp/brighton-connection-probe
xcrun simctl spawn booted /private/tmp/brighton-connection-probe \
  /private/tmp/brighton-connection-inputs.json > /private/tmp/brighton-connection-normal.jsonl
xcrun simctl spawn booted /private/tmp/brighton-connection-probe \
  /private/tmp/brighton-reverse-inputs.json > /private/tmp/brighton-connection-reverse.jsonl
xcrun simctl spawn booted /private/tmp/brighton-connection-probe \
  /private/tmp/brighton-connection-inputs.json --cancel-burst > /private/tmp/brighton-connection-burst.jsonl
xcrun simctl spawn booted /private/tmp/brighton-connection-probe \
  /private/tmp/brighton-connection-inputs.json --cancel-abba > /private/tmp/brighton-connection-abba.jsonl
```

工具输出的 `validated: false` 对人为取消是预期行为，应与非取消场景分开统计。命令退出不等于完整验收，仍须核对行数、错误码和校验字段。
