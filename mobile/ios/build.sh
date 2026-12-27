#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
output="${1:?请指定新输出目录的绝对路径}"
[[ "$output" == /* && ! -e "$output" ]] || { echo "需要尚不存在的绝对路径" >&2; exit 1; }
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
app="$output/Payload/AgentDock.app"
mkdir -p "$app"
cp Info.plist "$app/Info.plist"
# 可选：为特定证书预置 Bundle ID（如全能签的显式 App ID）。只改 Info.plist，
# 二进制不含 Bundle ID；同时把后台共享任务标识同步成 < bundle >.sharing。
bundle_override="${AGENTDOCK_BUNDLE_ID:-}"
if [[ -n "$bundle_override" ]]; then
    [[ "$bundle_override" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "非法 Bundle ID: $bundle_override" >&2; exit 1; }
    /usr/bin/python3 - "$app/Info.plist" "$bundle_override" <<'PYPLIST'
import plistlib, sys
path, bundle = sys.argv[1], sys.argv[2]
with open(path, "rb") as handle:
    info = plistlib.load(handle)
info["CFBundleIdentifier"] = bundle
info["BGTaskSchedulerPermittedIdentifiers"] = [bundle + ".sharing"]
with open(path, "wb") as handle:
    plistlib.dump(info, handle, fmt=plistlib.FMT_XML)
PYPLIST
fi
plutil -lint "$app/Info.plist"
# WQFiles 沙盒逃逸核心（GPL-3.0-or-later，见 Vendor/WQFiles/README.md）和它的 Objective-C 包装。
wqobj="$output/obj"
mkdir -p "$wqobj"
for src in Vendor/WQFiles/WQAccess.m Vendor/WQFiles/WQHotdog.m Vendor/WQFiles/WQLaunchServices.m \
           Vendor/WQFiles/WQLocalization.m Vendor/WQFiles/WQCore.m WQ/AgentDockWQ.m; do
    xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=16.0 -isysroot "$sdk" \
        -fobjc-arc -fmodules -fmodules-cache-path="$output/modules/ios" -O \
        -I Vendor/WQFiles -I WQ -c "$src" -o "$wqobj/$(basename "$src" .m).o"
done
xcrun --sdk iphoneos swiftc -swift-version 5 -parse-as-library -target arm64-apple-ios16.0 \
    -sdk "$sdk" -O -module-name AgentDock -import-objc-header Bridging-Header.h \
    -Xcc -I"$PWD/WQ" -Xcc -I"$PWD/Vendor/WQFiles" \
    -Xlinker -no_adhoc_codesign Sources/*.swift "$wqobj"/*.o \
    -framework UIKit -framework Foundation -framework Security -o "$app/AgentDock"
for scale in 2 3; do
    side=$((60*scale))
    sips -z "$side" "$side" ../../docs/assets/agentdock-logo.png --out "$app/AppIcon60x60@${scale}x.png"
done
xcrun lipo "$app/AgentDock" -verify_arch arm64
xcrun vtool -show-build "$app/AgentDock" | tee "$output/platform.txt"
grep -Eq 'platform +IOS$' "$output/platform.txt"
grep -Eq 'minos +16\.0$' "$output/platform.txt"
if codesign -d "$app/AgentDock" 2>/dev/null; then echo "Unexpected signature" >&2; exit 1; fi
cd "$output"
ipa_name="${AGENTDOCK_IPA_NAME:-AgentDock-Workbench-iPhone-unsigned}"
zip -q -r "$ipa_name.ipa" Payload
unzip -t "$ipa_name.ipa"
shasum -a 256 "$ipa_name.ipa" > "$ipa_name.ipa.sha256"
cat "$ipa_name.ipa.sha256"
