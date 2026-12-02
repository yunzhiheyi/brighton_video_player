# 剩余任务分批执行

按 v1.3 和原任务清单执行；原编号保留。每批先实现、回归、记录证据，再决定是否完成对应任务。部分实现和模拟器成功不能替代双端真机、业务 CDN、实际帧或性能验收。遇到外部条件不足时，记录具体缺项并继续可独立开发的部分。

| 批次 | 对应任务 | 工作与完成条件 | 当前状态 |
| --- | --- | --- | --- |
| 第七轮：原生运行基线 | T12/T15/T16、F07/I09 的模拟器部分 | 安装启动现有 Demo；三路线执行并保留失败、回退、未执行分母 | 已执行三路线，均超时；不通过 |
| 第八轮：交接修复与可控媒体 | T12/T13/T16/T19 的独立部分 | 单播切换等待释放；超时/失败阻止接管；本地 faststart/尾部 moov 的原生路线对照；导出报告复核 | 完成本批范围：交接修复、三路线本地媒体各 10/10；原任务最终真机验收仍待完成 |
| 第九轮：原生证据与共享源 | T21/T22 | 分平台实现后端接入、源/缓存及取消；事件关联资源、会话、操作和输出代次；真实输出证据按等级报告 | 已完成 iOS 可选 Texture 新帧/PTS、Android 可选 Media3 渲染前 PTS/无 PTS 首帧回调，均有操作/输出代次和取消隔离；Android 原生 MP4 共享缓存/有界预取已落地；iOS MP4 区间供数/共享内存缓存与 preroll 已落地；prepared-source 接管、业务/真机和最终验收仍待推进 |
| 第十轮：预载接管 | T23 | 在第九轮后验证 L3 player/Surface 与音频移交、失败回滚及 L2 降级 | 已落地 iOS 同一 player/item/纹理与 Android 同一 ExoPlayer/Surface 双槽接管原型、原生声音/焦点租约与回滚、数据预载降级；真机/可见画面/硬件音频、资源/性能与最终门禁待完成 |
| 第十一轮：业务与性能验收 | T12/T13/T15/T16/T19/T20/T24/T25、F07/V05/V06/I09/I10 | 双端真机、至少 12 条真实业务 MP4、业务 A/B 页面；三路线、准确目标画面、覆盖率/流量、内存/功耗/发热/长时滑动，冻结门槛 | 已接入 15 条 Housebell，Android 模拟器整页滑动/Profile 与后续目标帧通过；iOS 真实素材冷启动、旋转与完整序列也已通过；业务工程与双端物理设备门禁仍待完成 |
| 第十二轮：格式与发布 | T26/T27/T28 | HLS 专项适配与回归；按业务确定其他格式；SDK/系统兼容、迁移、灰度和回退验收 | 待开发/验收；HLS 不阻塞首期 MP4 发布 |

## 当前执行证据

- 第七轮：[模拟器公网基线](playback-engine-batch7-validation.md)。
- 第八轮：[交接修复与本地媒体验证](playback-engine-batch8-validation.md)。
- 所有原任务的最终状态仍以 [原任务清单](playback-engine-tasks.md) 为准；本文件不另行把部分进度标成最终完成。

## 外部输入

业务 A/B 页工程路径、Android 手机及已就绪的 iOS 真机/签名；本机已采集 15 条 Housebell 配置，七牛供应商归属尚未确认。2026-11-28 的设备复查：ADB 37.0.3 设备列表为空；devicectl 可读取设备，其中物理 iPhone unavailable。当前权限下 CoreSimulator 可用，旧会话中 EPERM/服务连接错误已解除。

第九轮前置：[范围加载失败诊断](playback-engine-batch9-validation.md)；原生子批次：[iOS Texture 帧证据](playback-engine-batch9-native-validation.md)。T21/T22 的完整验收尚未完成。

第九轮原生子批次 B：[Android Media3 帧证据](playback-engine-batch9-android-validation.md)。两平台回调已接入，但原生共享源/缓存、AVFoundation 区间/preroll 及最终输出验收仍未完成，下一子批次继续共享源接入。

第九轮原生子批次 C：[Android MP4 原生共享缓存](playback-engine-batch9-native-cache-validation.md)。预取与播放已通过同一缓存实际复用；下一子批次推进 iOS 区间供数/preroll。MediaSource/decoder 预载接管、缓存恢复/自动回退与真机门禁仍未完成。

第九轮原生子批次 D：[iOS 区间供数与 preroll](playback-engine-batch9-ios-range-preroll-validation.md)。已完成 MP4 原型、增量消费、共享取消与准备失效、竖屏交互及模拟器验证；T21/T22 整体仍未验收。后续推进原生 Feed 预载/接管与 L3，配合真实业务和物理设备验证；iOS 内存缓存不等于持久缓存或跨进程验收。

第十轮 iOS 子批次：[原生 Feed 与 L3 接管原型](playback-engine-batch10-ios-native-feed-validation.md)。已验证待机零进度与暂停静音、同一 player/纹理复用、接管后持续新帧、失效重建、无纹理消费回滚与数据降级。后续推进 Android 对应实现和双端物理设备的输出/音频/资源门禁；不以模拟器原型勾选 T23 总验收。

第十轮 Android 子批次：[原生 Feed 与 L3 接管原型](playback-engine-batch10-android-native-feed-validation.md)。同一 player/Surface、暂停待机与分级输出、单音频焦点/控制版本、失效回滚和数据降级已落地；双端原型不替代 T21/T22/T23 的业务、可见输出、硬件音频及物理设备总验收。

第十一轮首批：[Housebell 真实素材与整页滑动](playback-engine-batch11-housebell-swipe-validation.md)。15 条原始视频已接入，Android 原生进度与后续目标帧 15/15；修复预测抢占、旧完成回调、释放视图与高码率缓冲。iOS 本地手势回归通过，真实第一条冷启动仍失败，后续 14 条未运行；物理设备与性能/发布门禁保持待完成。

第十一轮 iOS 后续批次：[真实素材冷启动与连续播放](playback-engine-batch12-ios-cold-start-validation.md)。修复范围供数 MIME、传输窗口、冷路径 preroll、旋转合成和授权内缓冲恢复；15/15 真实素材的竖屏整页手势、持续进度与后续目标帧通过，11 次 L3 复用。前批第一条失败记录仍保留为历史；T22/T23 的真机、可见画面/硬件音频和发布性能门禁保持未完成。

第十一轮快滑第一批：[旧等待取消与最新选择抢占](playback-engine-batch13-fast-swipe-validation.md)。继续双槽，下一批推进三槽和方向/速度预算；可控抢占通过不替代公网供数、真机和最终性能验收。

第十一轮三槽与供数恢复：[本批实现及验证](playback-engine-batch14-three-slot-recovery-validation.md)。已推进三会话池、独立邻近准备、完整片段保留、有限传输/选中项恢复及目标帧停住等待挂载；公网冷启动、动态资源策略和真机性能门禁继续待完成。

第十一轮 Flutter Feed 整合：[公开组件与完整交互](playback-engine-batch15-flutter-feed-validation.md)。已整合 Flutter 信息层、方向手势、进度、顶部刷新、接口分页、旧任务撤销、三槽与当前缓冲恢复后的邻居预载，普通入口演示包构建号 2005，保持竖屏。后续优先处理公网未预载项等待、真实业务 Flutter 工程接入，以及真机/弱网长时间滑动验收；模拟器功能通过不替代这些门槛。

第十一轮尾页与数据窗口：[第十七批验证](playback-engine-batch17-feed-tail-validation.md)。尾页重复检查 loader、立即反向滑动、独立三条数据头预取、Android 供数优先级和 iOS 起播/正文缓存分组已完成；真实素材 29 次顺序及返回播放均提供新帧，普通入口构建号 2007，竖屏。仍有公网秒级冷项与返回长尾；下一批优先原生 iOS 持久缓存、按素材/网络调整预算和缓冲水位，其后进行宿主业务与真机长时间验收。对应 [官方策略覆盖](ios-short-video-strategy-audit.md) 已逐项标明，T22/T23、ICF06、TSR06、FFC-06 继续未完成。

第十一轮 iOS 持久缓存与水位：[第十八批验证](playback-engine-batch18-ios-persistence-validation.md)。已落地 256MiB 磁盘缓存、读写优先级与校验恢复、5 秒 / 1.5 秒滞回水位、冷路径缓冲就绪后的静音取首帧，以及缓存快切后立即拖动进度的元数据竞态修复。真实完整列表与重启后共 58 次播放/新帧通过；重启返回中位 79.5ms、最慢 521ms。全冷轮仍有供数失败，快滑仍观察到 1.3 秒源初始化；下一批围绕原生源建立、未命中供数和按实际码率的起播预算继续缩短长尾。普通入口 iOS 演示构建号 2008，竖屏；真机、弱网长时间及性能总验收仍未完成。


最新 iOS 冷路径前置见 [第十九批](playback-engine-batch19-ios-cold-supply-validation.md)；本轮 [第二十批](playback-engine-batch20-ios-public-cold-validation.md) 增加选中源头/尾并行、短读供数余量和已发布缓存唤醒，并省去全新播放器首次重复零点 seek。受控冷起播缩短，但公网整轮中位仍未证明下降；最后冷轮与进程重启各 29 次播放/新帧通过，普通入口 2010 保持竖屏上下滑动。后续仍优先处理公网实际响应、码率/网络预算和业务可用版本，双端真机与性能总门禁保持待完成。
