# iOS 模拟器启动验证

日期：2026-11-28。版本：0.1.1+2。

## 构建与产物

- 发布依赖下完成 Pods-Runner、Runner 的 Debug / iphonesimulator / arm64 编译，两次均 BUILD SUCCEEDED。
- Runner、App.framework、Flutter.framework、video_player_avfoundation.framework 的 Mach-O 均为 IOSSIMULATOR、最低系统 15.0。Runner Info.plist 为 iPhoneSimulator。
- 应用位于 `example/build/demo/ios-simulator/Runner.app`。归档 `example/build/demo/brighton-player-ios-arm64-simulator-0.1.1.zip` 包含应用及启动脚本；大小与 SHA256 见 [产物清单](playback-engine-ios-simulator-artifacts.json)。
- 使用与第六轮相同的隔离 Flutter/CocoaPods 环境和两阶段 project 构建方式，单独指定 Simulator 构建目录。

## 启动结果

本机存在 iOS 27.0 运行时注册记录，记录指向的运行时路径可读取，并存在 iPhone 17、iPhone 18 Pro 等已关闭模拟器的设备元数据。

旧位置的 Simulator.app 不存在；当前 Xcode 安装中存在 DeviceHub.app，其可执行文件也存在。`open -a` 启动 DeviceHub 返回 LaunchServices -10827；不能仅凭该错误认定安装损坏。直接启动其 DevicesTrampoline 后仍无法通过 simctl 连接服务。

`simctl list devices`、`simctl list runtimes` 和针对已有 iPhone 17 的 `simctl boot` 均失败：CoreSimulatorService connection invalid/refused，同时出现用户日志路径 Operation not permitted。无法从当前会话确定 macOS 本机服务是否也存在故障。未修改系统服务、权限、Xcode 安装或用户 HOME。

**当前未完成模拟器启动、应用安装、应用启动和播放验证。** 编译成功没有计为这些检查通过。

## 启动脚本

仓库根目录执行：

```bash
zsh tool/run_ios_simulator.command
```

脚本先校验输入应用是 Simulator 构建，尝试打开本机 DeviceHub/Simulator，然后查询可用 iPhone（优先已启动设备）、等待启动、安装并发出启动请求。可传入其他预编译 Simulator App 路径；`SIMULATOR_UDID` 可指定可用设备。脚本不下载运行时、不擦除设备、不申请签名。

本轮 `zsh -n` 语法检查通过。在当前会话执行脚本仍停在 CoreSimulator 查询失败，未执行安装或应用启动。需要在 macOS 本机终端执行后验证服务和实际界面；安装完成后进入 Feed demo，可按三条路线运行内置 11 条样本的检查。模拟器结果不能替代真机性能、首帧和功耗验收。
