#!/bin/zsh
set -euo pipefail

# Accept a prebuilt Simulator app, or use the locally prepared Demo.
script_dir=${0:A:h}
if (( $# > 0 )); then
  app_bundle=$1
elif [[ -d "$script_dir/Runner.app" ]]; then
  app_bundle="$script_dir/Runner.app"
else
  app_bundle="$script_dir/../example/build/demo/ios-simulator/Runner.app"
fi

if [[ ! -d "$app_bundle" ]]; then
  print -u2 "找不到模拟器应用：$app_bundle"
  print -u2 '请先准备 Simulator 构建，或将 Runner.app 路径作为第一个参数。'
  exit 1
fi
platform=$(/usr/libexec/PlistBuddy -c 'Print :DTPlatformName' "$app_bundle/Info.plist")
if [[ "$platform" != iphonesimulator ]]; then
  print -u2 '此应用不是 iOS Simulator 构建，请使用模拟器专用的 Runner.app。'
  exit 1
fi
bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app_bundle/Info.plist")

developer_dir=$(xcode-select -p)
for simulator_ui in "${developer_dir:h}/Applications/DeviceHub.app" "$developer_dir/Applications/Simulator.app"; do
  if [[ -d "$simulator_ui" ]]; then
    if ! open -a "$simulator_ui"; then
      print -u2 '模拟器窗口未打开；继续尝试启动服务和安装应用。'
    fi
    break
  fi
done

device_list=$(mktemp -t brighton-simulator)
trap 'rm -f "$device_list"' EXIT
if ! xcrun simctl list devices available --json > "$device_list"; then
  print -u2 '无法连接 CoreSimulator 服务。请在 macOS 本机终端运行此脚本；若仍失败，请先在 Xcode 中检查 Device Hub 和模拟器运行时。'
  exit 1
fi

selection=$(/usr/bin/python3 - "$device_list" "${SIMULATOR_UDID:-}" <<'PY'
import json
import sys

with open(sys.argv[1]) as source:
    groups = json.load(source)['devices']
devices = [device for runtime, group in groups.items() if '.iOS-' in runtime
           for device in group if device.get('isAvailable')]
requested = sys.argv[2]
if requested:
    choices = [device for device in devices if device['udid'] == requested]
else:
    choices = [device for device in devices if device['name'].startswith('iPhone')]
    choices.sort(key=lambda device: device['state'] != 'Booted')
if not choices:
    sys.exit('未找到可用的 iOS 模拟器。请在 Xcode Device Hub 中创建 iPhone，或检查 SIMULATOR_UDID。')
device = choices[0]
print(device['udid'], device['state'], device['name'], sep='\t')
PY
)
IFS=$'\t' read -r simulator_id simulator_state simulator_name <<< "$selection"
print "使用模拟器：$simulator_name ($simulator_id)"
if [[ "$simulator_state" != Booted ]]; then
  xcrun simctl boot "$simulator_id"
fi
xcrun simctl bootstatus "$simulator_id" -b
xcrun simctl install "$simulator_id" "$app_bundle"
xcrun simctl launch --terminate-running-process "$simulator_id" "$bundle_id"
print '播放器 Demo 已收到启动请求。进入 Feed demo 可运行播放检查。'
