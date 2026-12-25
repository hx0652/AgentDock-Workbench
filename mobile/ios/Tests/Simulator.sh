#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
output="${1:?请指定新输出目录的绝对路径}"
case "${2:?请指定 build、boot 或 launch}" in
build)
    [[ "$output" == /* && ! -e "$output" ]] || { echo "需要尚不存在的绝对路径" >&2; exit 1; }
    app="$output/AgentDock.app"
    mkdir -p "$app"
    sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
    arch="$(uname -m)"
    cp Info.plist "$app/Info.plist"
    plutil -replace CFBundleSupportedPlatforms.0 -string iPhoneSimulator "$app/Info.plist"
    # 模拟器使用独立产物，真机 IPA 始终使用 iphoneos SDK。
    xcrun --sdk iphonesimulator swiftc -swift-version 5 -parse-as-library -target "$arch-apple-ios16.0-simulator" \
        -sdk "$sdk" -module-name AgentDock Sources/*.swift -o "$app/AgentDock"
    codesign --force --sign - "$app"
    ;;
boot)
    test -x "$output/AgentDock.app/AgentDock"
# 只在独立 CI 环境启动已安装运行时中的一台 iPhone。
device="$(xcrun simctl list devices available -j | python3 -c '
import json, sys
devices = json.load(sys.stdin)["devices"]
phones = [(tuple(map(int, key.split("iOS-")[1].split("-"))), d["name"], d["udid"])
          for key, values in devices.items() if ".iOS-" in key
          for d in values if d["name"].startswith("iPhone") and d["isAvailable"]]
if not phones:
    sys.exit("No available iPhone simulator")
runtime, name, udid = max(phones)
print("iPhone simulator", name, "iOS", runtime, file=sys.stderr)
print(udid)
')"
xcrun simctl bootstatus "$device" -b
    printf '%s\n' "$device" > "$output/simulator-id"
    ;;
launch)
    app="$output/AgentDock.app"
    bundle="$(plutil -extract CFBundleIdentifier raw -o - "$app/Info.plist")"
    device="$(cat "$output/simulator-id")"
    xcrun simctl install "$device" "$app"
    result="$(xcrun simctl launch "$device" "$bundle")"
    echo "$result"
    pid="${result##* }"
    [[ "$pid" =~ ^[0-9]+$ ]]
    sleep 8
    ps -ww -p "$pid" -o command= | grep -F 'AgentDock.app/AgentDock'
    xcrun simctl io "$device" screenshot --type=png "$output/launch.png"
    test -s "$output/launch.png"
    ;;
*) echo "未知的模拟器测试步骤" >&2; exit 1 ;;
esac
