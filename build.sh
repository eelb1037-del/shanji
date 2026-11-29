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

# 注:显式 -target/-platform_version 压低 LC_BUILD_VERSION(minos 14.0 / sdk 26.5)。
# 不指定时 swiftc 会把宿主版本(27.x)写进二进制,旧系统兼容性和语义上都更稳妥。
# (注意:这只是构建卫生,Dock 图标玻璃底板的开关不在二进制版本——
# 在 icns 的 ic07 图稿形状,见 packaging/make-icon.swift 头注。)
# minos 最低 14.0:toolbar(removing:) 的要求。
swiftc -O -swift-version 5 -parse-as-library \
  -target arm64-apple-macos14.0 \
  -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker 26.5 \
  $SDK_FLAG Lib.swift main.swift -o "$APP/Contents/MacOS/Shanji"
cp Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp packaging/AppIcon2.icns "$APP/Contents/Resources/AppIcon2.icns"
# 运行时程序坞图标(见 main.swift AppDelegate):旧式 icns 会被系统加玻璃底板,
# 与 md-reader 的 app.dock.setIcon 同机制,用 PNG 保证运行中砖块为原始细边框八角
cp packaging/DockIcon-512.png "$APP/Contents/Resources/DockIcon-512.png"
# 注:显式指定 designated requirement(按 Bundle ID 匹配,而非默认的 cdhash)。
# ad-hoc 签名默认每次构建 cdhash 都变,TCC 会把新构建当作另一个 App,
# 文稿夹访问授权每次都要重弹;固定 DR 后授权一次即永久生效。
codesign --force --sign - --requirements '=designated => identifier "com.shanji.app"' "$APP"

echo "✅ 构建完成:$(pwd)/$APP"
