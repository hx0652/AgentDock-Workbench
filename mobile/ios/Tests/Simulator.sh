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
    # 与 Xcode 的模拟器构建一样，将模拟器专用的应用标识放入 __TEXT。
    # 真机签名时，应用标识由安装者的证书和描述文件决定。
    bundle="$(plutil -extract CFBundleIdentifier raw -o - "$app/Info.plist")"
    entitlements="$output/Simulator.xcent"
    plutil -create xml1 "$entitlements"
    plutil -insert application-identifier -string "SIMULATOR1.$bundle" "$entitlements"
    plutil -insert keychain-access-groups -json '[]' "$entitlements"
    plutil -insert keychain-access-groups.0 -string "SIMULATOR1.$bundle" "$entitlements"
    plutil -lint "$entitlements"
    wqobj="$output/obj"
    mkdir -p "$wqobj"
    for src in Vendor/WQFiles/WQAccess.m Vendor/WQFiles/WQHotdog.m Vendor/WQFiles/WQLaunchServices.m \
               Vendor/WQFiles/WQLocalization.m Vendor/WQFiles/WQCore.m WQ/AgentDockWQ.m; do
        xcrun --sdk iphonesimulator clang -target "$arch-apple-ios16.0-simulator" -isysroot "$sdk" \
            -fobjc-arc -fmodules -fmodules-cache-path="$output/modules/simulator" -O \
            -I Vendor/WQFiles -I WQ -c "$src" -o "$wqobj/$(basename "$src" .m).o"
    done
    xcrun --sdk iphonesimulator swiftc -swift-version 5 -parse-as-library -target "$arch-apple-ios16.0-simulator" \
        -sdk "$sdk" -module-name AgentDock -D AGENTDOCK_SIMULATOR_CHECK -import-objc-header Bridging-Header.h \
        -Xcc -I"$PWD/WQ" -Xcc -I"$PWD/Vendor/WQFiles" \
        -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __entitlements -Xlinker "$entitlements" \
        Sources/*.swift Tests/SimulatorKeychain.swift Tests/SimulatorBackground.swift Tests/RemoteEdits.swift \
        "$wqobj"/*.o -framework UIKit -framework Foundation -framework Security -o "$app/AgentDock"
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
    data="$(xcrun simctl get_app_container "$device" "$bundle" data)"
    report_launch_failure() {
        local result=$?
        if [[ "$result" -ne 0 ]]; then
            for item in "$data/tmp/simulator-stage" "$output/startup.stderr" "$output/relaunch.stderr"; do
                if [[ -s "$item" ]]; then
                    echo "AgentDock simulator diagnostics: $(basename "$item")" >&2
                    tail -c 5000 "$item" >&2
                    echo >&2
                fi
            done
        fi
        exit "$result"
    }
    trap report_launch_failure EXIT
    result="$(xcrun simctl launch --stderr="$output/startup.stderr" "$device" "$bundle")"
    echo "$result"
    pid="${result##* }"
    [[ "$pid" =~ ^[0-9]+$ ]]
    for tick in {1..45}; do
        if [[ -f "$data/tmp/remote-edits-pass" ]]; then break; fi
        if ! kill -0 "$pid" 2>/dev/null; then echo "Simulator app exited during check $tick/45" >&2; exit 1; fi
        sleep 1
    done
    grep -qx 'PASS' "$data/tmp/remote-edits-pass"
    echo "PASS: iPhone simulator completed keychain and actual remote file mutation checks"
    sleep 8
    ps -ww -p "$pid" -o command= | grep -F 'AgentDock.app/AgentDock'
    xcrun simctl io "$device" screenshot --type=png "$output/launch.png"
    test -s "$output/launch.png"
    xcrun simctl terminate "$device" "$bundle"
    second="$(xcrun simctl launch --stderr="$output/relaunch.stderr" "$device" "$bundle" --verify-relaunch)"
    pid="${second##* }"
    [[ "$pid" =~ ^[0-9]+$ ]]
    for tick in {1..60}; do
        if [[ -f "$data/tmp/mcp-relaunch-pass" ]]; then break; fi
        if ! kill -0 "$pid" 2>/dev/null; then echo "App stopped during keychain check $tick/60" >&2; exit 1; fi
        sleep 1
    done
    grep -qx 'PASS' "$data/tmp/mcp-relaunch-pass"
    echo "PASS: custom duration restored after relaunch"
    echo "PASS: UIKit scene, pending and cancelled documents, single-file grant restored offline and read-only"
    echo "PASS: original edit through node protocol, private Inbox and explicit copy import"
    echo "PASS: MCP credentials survived process restart and were explicitly forgotten"
    test -s "$data/tmp/scheduler-result"
    echo "PASS: native scheduler response and stop handling, $(cat "$data/tmp/scheduler-result")"
    ;;
*) echo "未知的模拟器测试步骤" >&2; exit 1 ;;
esac
