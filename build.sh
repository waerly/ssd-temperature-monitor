#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
app_path="$PWD/SSD 温度监测.app"
mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources"
cp Info.plist "$app_path/Contents/Info.plist"
cp assets/AppIcon.icns "$app_path/Contents/Resources/AppIcon.icns"
swiftc -module-cache-path /private/tmp/ssd-temperature-swift-cache -O SSDTemperature.swift -o "$app_path/Contents/MacOS/SSDTemperature"
codesign --force --sign - --identifier org.ssdtemperature.monitor "$app_path"
"$app_path/Contents/MacOS/SSDTemperature" --self-test
echo "已构建：$app_path"
