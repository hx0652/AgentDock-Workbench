#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
output="${1:?请指定新输出目录的绝对路径}"
[[ "$output" == /* && ! -e "$output" ]] || { echo "需要尚不存在的绝对路径" >&2; exit 1; }
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
app="$output/Payload/AgentDock.app"
mkdir -p "$app"
cp Info.plist "$app/Info.plist"
plutil -lint "$app/Info.plist"
xcrun --sdk iphoneos swiftc -swift-version 5 -parse-as-library -target arm64-apple-ios16.0 \
    -sdk "$sdk" -O -module-name AgentDock -Xlinker -no_adhoc_codesign Sources/*.swift -o "$app/AgentDock"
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
zip -q -r AgentDock-Workbench-iPhone-unsigned.ipa Payload
unzip -t AgentDock-Workbench-iPhone-unsigned.ipa
shasum -a 256 AgentDock-Workbench-iPhone-unsigned.ipa > AgentDock-Workbench-iPhone-unsigned.ipa.sha256
cat AgentDock-Workbench-iPhone-unsigned.ipa.sha256
