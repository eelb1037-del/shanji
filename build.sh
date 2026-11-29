#!/bin/bash
# 构建闪记.app(原生 SwiftUI,无第三方依赖)
set -euo pipefail
cd "$(dirname "$0")"

APP="build/闪记.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS"

# 注:27.x SDK 的 SwiftUI 属性包装已改为宏,而 CommandLineTools 缺少 SwiftUIMacros 插件。
# 本机存在 26.5 SDK 时用之;GitHub Actions 等全量 Xcode 环境用默认 SDK。
SDK_265="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
SDK_FLAG=""
[ -d "$SDK_265" ] && SDK_FLAG="-sdk $SDK_265"

swiftc -O -swift-version 5 -parse-as-library $SDK_FLAG Lib.swift main.swift -o "$APP/Contents/MacOS/Shanji"
cp Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp packaging/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# 注:显式指定 designated requirement(按 Bundle ID 匹配,而非默认的 cdhash)。
# ad-hoc 签名默认每次构建 cdhash 都变,TCC 会把新构建当作另一个 App,
# 文稿夹访问授权每次都要重弹;固定 DR 后授权一次即永久生效。
codesign --force --sign - --requirements '=designated => identifier "com.shanji.app"' "$APP"

echo "✅ 构建完成:$(pwd)/$APP"
