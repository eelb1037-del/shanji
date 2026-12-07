#!/bin/bash
# 构建闪记.app(原生 SwiftUI,无第三方依赖)
set -euo pipefail
cd "$(dirname "$0")"

APP="build/闪记.app"
mkdir -p build
STAGE=$(mktemp -d build/.shanji-build.XXXXXXXX)
trap 'rm -rf "$STAGE"' EXIT
STAGED_APP="$STAGE/闪记.app"
mkdir -p "$STAGED_APP/Contents/MacOS"

# 注:27.x SDK 的 SwiftUI 属性包装已改为宏,而 CommandLineTools 缺少 SwiftUIMacros 插件。
# 本机存在 26.5 SDK 时用之;GitHub Actions 等全量 Xcode 环境用默认 SDK。
SDK_265="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
SDK_FLAG=""
[ -d "$SDK_265" ] && SDK_FLAG="-sdk $SDK_265"

# 注:显式 -target/-platform_version 压低 LC_BUILD_VERSION(minos 14.0 / sdk 26.5)。
# 不指定时 swiftc 会把宿主版本(27.x)写进二进制,旧系统兼容性和语义上都更稳妥。
# minos 最低 14.0:toolbar(removing:) 的要求。
swiftc -O -swift-version 5 -parse-as-library \
  -module-cache-path build/.module-cache \
  -target arm64-apple-macos14.0 \
  -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker 26.5 \
  $SDK_FLAG NoteStore.swift EditorStyle.swift NoteEditor.swift Snapshot.swift main.swift -o "$STAGED_APP/Contents/MacOS/Shanji"
cp Info.plist "$STAGED_APP/Contents/Info.plist"
mkdir -p "$STAGED_APP/Contents/Resources"
cp packaging/AppIcon3.icns "$STAGED_APP/Contents/Resources/AppIcon3.icns"
# 运行时程序坞图标(见 main.swift AppDelegate):旧式 icns 会被系统加玻璃底板,
# 与 md-reader 的 app.dock.setIcon 同机制,用 PNG 保证运行中砖块为原始图稿
cp packaging/DockIcon-512.png "$STAGED_APP/Contents/Resources/DockIcon-512.png"
# 注:显式指定 designated requirement(按 Bundle ID 匹配,而非默认的 cdhash)。
# ad-hoc 签名默认每次构建 cdhash 都变,TCC 会把新构建当作另一个 App,
# 文稿夹访问授权每次都要重弹;固定 DR 后授权一次即永久生效。
codesign --force --sign - --requirements '=designated => identifier "com.shanji.app"' "$STAGED_APP"
codesign --verify --strict "$STAGED_APP"

# 保留 .app 目录本身，让程序坞的文件书签在重建后仍指向同一个目录。
LOCK="build/.publish-lock"
if ! mkdir "$LOCK"; then
  echo "无法取得应用更新锁：$LOCK" >&2
  exit 1
fi
trap 'rmdir "$LOCK"; rm -rf "$STAGE"' EXIT
mkdir -p "$APP"
if [ -d "$APP/Contents" ]; then
  mv "$APP/Contents" "$STAGE/previous-contents"
fi
if ! mv "$STAGED_APP/Contents" "$APP/Contents"; then
  if [ -d "$STAGE/previous-contents" ] && ! mv "$STAGE/previous-contents" "$APP/Contents"; then
    trap 'rmdir "$LOCK"' EXIT
    echo "旧应用内容保留在：$STAGE/previous-contents" >&2
  fi
  exit 1
fi

echo "✅ 构建完成:$(pwd)/$APP"
