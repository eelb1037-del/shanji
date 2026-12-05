#!/bin/bash
# 编译并运行数据层逻辑测试
set -euo pipefail
cd "$(dirname "$0")"

mkdir -p build-test
swiftc -swift-version 5 NoteStore.swift EditorStyle.swift NoteEditor.swift test.swift -o build-test/run-tests
./build-test/run-tests
