# swift-config.sh — build.sh 和 test.sh 共用的编译参数。只被 source,不直接执行。
# 两个脚本各写一份的话迟早对不上:测试编不过应用能编的参数,或者反过来。

# 注:27.x SDK 的 SwiftUI 属性包装已改为宏,而 CommandLineTools 缺少 SwiftUIMacros 插件。
# 本机存在 26.5 SDK 时用之;GitHub Actions 等全量 Xcode 环境用默认 SDK。
SHANJI_SDK_265="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
SHANJI_SDK_FLAG=""
if [ -d "$SHANJI_SDK_265" ]; then SHANJI_SDK_FLAG="-sdk $SHANJI_SDK_265"; fi

# 注:显式 -target/-platform_version 压低 LC_BUILD_VERSION(minos 14.0 / sdk 26.5)。
# 不指定时 swiftc 会把宿主版本(27.x)写进二进制,旧系统兼容性和语义上都更稳妥。
# minos 最低 14.0:toolbar(removing:) 的要求。
SHANJI_SWIFTC_FLAGS="-swift-version 5 -target arm64-apple-macos14.0 -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker 26.5"

# 应用的全部源文件。main.swift 是入口,只能和其它文件一起、按 -parse-as-library 整体编译
SHANJI_APP_SOURCES="VaultFormat.swift NoteStore.swift EditorStyle.swift NoteEditor.swift SyncEngine.swift SyncSettings.swift Snapshot.swift main.swift"

# source 的返回值是最后一条命令的状态:上面那个 if 在 SDK 不存在时返回 1,会让调用方的 set -e 直接退出
true
