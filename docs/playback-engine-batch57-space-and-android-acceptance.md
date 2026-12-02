# 第五十七批：空间清理与 Android 补验

日期：2026-12-01。先清理可重建缓存，再补齐上一批缺少的 Android 单播放器验收。本批没有修改插件、示例或测试源码，104 个库 / 原生源码配置指纹全部不变；核心播放策略继续冻结，没有追加 Feed 滑动测试。

## 空间清理

清理约 **3.90GiB 存量编译缓存**：

- 本项目 Dart / Flutter 测试缓存、历史 Flutter 编译目录和 hooks 编译缓存。
- 已用 `info.plist` 确认属于本项目示例的 Xcode DerivedData；其他项目的 DerivedData 保留。
- 约 2.38GiB 的 Gradle 9.3.1 编译缓存。清理前确认没有该版本的运行进程；本工程使用的 8.14.4 缓存、共享模块依赖下载和 Gradle wrapper 均保留。

源码、原始视频、测试报告、已归档交付包和 AVD 数据盘均保留。上一批 iOS 2034 交付包及报告的 SHA-256 校验一致。清理清单及清理时可用空间记录见 `example/build/demo/batch57-evidence/space-cleanup.json`。清理的文件占用与系统可用空间变化分别记录，不能把两者直接等同；本轮编译结束后另外清理新生成的临时产物。

结束时另清理本轮约 1.45GiB 临时编译产物，可用空间记录为 **5.27GiB**。临时服务及本轮 Android 模拟器已停止，18864 映射撤销，锁文件与本地构建配置恢复。

## 修正模拟器启动参数

上一批启动没有显式指定原有 `userdata-small.img`，触发按 6GiB 配置创建另一数据盘的空间检查，要求约 7.2GiB 可用空间。本轮显式复用已有 2GiB 数据盘，未 wipe AVD，也没有创建新的 6GiB 数据文件：

```bash
/Users/hejun/Library/Android/sdk/emulator/emulator \
  -avd BrightonBatch46 -port 5560 \
  -data /Users/hejun/.android/avd/BrightonBatch46.avd/userdata-small.img \
  -partition-size 2048 -no-window -no-audio -no-snapshot \
  -no-boot-anim -gpu swiftshader -memory 1536
```

Android API 35 ARM64 模拟器成功启动。测试全部显式指定 `emulator-5560`；未使用连接的实体设备。首轮 Flutter 测试因测试包版本 2 低于旧演示 2033，自动替换了本模拟器中的旧演示应用，日志原样保留；验收后重新安装普通竖屏演示 2034，归档旧包未变。

## Android 验收结果

沿用上一批增强后的相同断言、默认缓存适配器和默认官方播放器。使用原始 `02.mp4`，4370123 字节，SHA-256 为 `5ef9c6015a83b692677bfecf4cab8622317278a8374ccb5e86098926d3cf7d35`。完成缓存后将源站切为 503，校验代理整文件，再执行真实原生播放、75% 定位、结束重播和关闭。

| 场景 | 结果 | 离线源站 HEAD / GET 增量 | 视频图层 | 关闭后原生实例 |
| --- | --- | --- | --- | --- |
| 正常结束重播 | 通过 | 0 / 0 | 连续取样不同 | 不可查询 |
| 结束暂停回执延迟 300ms | 通过 | 0 / 0 | 连续取样不同 | 不可查询 |
| 结束暂停回执延迟 600ms | 通过 | 0 / 0 | 连续取样不同 | 不可查询 |

合计 **3/3 通过**。完整缓存状态和删除检查均通过，结束时无活跃下载任务、无下载失败记录。两个延迟场景透明转发全部原生命令，仅在测试中延迟指定的暂停回执；实测顺序为 `结束 pause → seek(15967) → seek(0) → play`，确认旧末尾定位先结束、用户重播定位后执行。

验收要求重播原生位置进入前半段且超过 1.2 秒，再继续前进至少 500ms，同时要求两次仅含视频图层的栅格取样发生变化。300 / 600ms 是故障注入参数，不是自然网络或生产暂停时延；本轮没有测量公网首帧提升。

上一批 iOS 对应三场景已通过，本轮补齐 Android。上一批主库 264 项、示例 128 项及静态检查结果保留；由于没有源码变更，本轮没有重复运行这 392 项，也不将它们记作本轮新增通过。

## 交付与范围

- 普通 Android ARM64 Debug 演示更新为 **2034**，沿用五条 Housebell 原始公网 URL、direct 默认配置和竖屏；已在模拟器安装启动并归档为 `example/build/demo/brighton-housebell-single-android-debug-2034.apk`。
- 机器结果：[本批结果 JSON](playback-engine-batch57-results.json)。完整日志、清理清单、原生指令记录、源码指纹与交付校验单保存在 `example/build/demo/batch57-evidence/`。
- 本批只补验所列单播放器缓存离线重播和资源释放路径，不代表五条公网全片矩阵、长时间资源压力、双端真机或全部功能验收完成。历史公网长等待、旧 SDK 无 Range、准备 HEAD 连接边界、新加坡完整正文和自定义 playerFactory 的边界继续保留。
