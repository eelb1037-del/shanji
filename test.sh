#!/bin/bash
# 编译并运行数据层逻辑测试,再对整个应用做一遍类型检查
set -euo pipefail
cd "$(dirname "$0")"

mkdir -p build-test
# SDK 与目标版本来自 swift-config.sh。测试编译也要：SyncSettings.swift 里的 SwiftUI 属性包装是宏，
# 27.x SDK 的 CommandLineTools 缺宏插件（CI 的全量 Xcode 没这个问题，那边的 SHANJI_SDK_FLAG 是空的）
source swift-config.sh
swiftc $SHANJI_SWIFTC_FLAGS $SHANJI_SDK_FLAG VaultFormat.swift NoteStore.swift EditorStyle.swift NoteEditor.swift SyncEngine.swift SyncSettings.swift test.swift SyncEngineTests.swift -o build-test/run-tests
./build-test/run-tests

# 应用入口(main.swift、Snapshot.swift)不在上面的测试编译里。按 build.sh 相同的参数做一遍类型检查,
# 免得「测试全绿但应用编不过」
swiftc -typecheck -parse-as-library -module-cache-path build-test/.module-cache \
  $SHANJI_SWIFTC_FLAGS $SHANJI_SDK_FLAG $SHANJI_APP_SOURCES
echo "✅ 整个应用类型检查通过"
