#!/bin/bash
# build.sh [输出文件] — 用与应用相同的优化参数编译基准。
# SRC=<源代码树> 指定要测的代码（默认是本仓库；对比改动前后时换成另一棵树，例如 git worktree）。
set -euo pipefail
cd "$(dirname "$0")"
OUT="${1:-$PWD/bench}"
SRC="${SRC:-$(cd .. && pwd)}"
SDK_265="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
ARGS=()
[ -d "$SDK_265" ] && ARGS+=(-sdk "$SDK_265")
mkdir -p "$(dirname "$OUT")"
VAULT=()
[ -f "$SRC/VaultFormat.swift" ] && VAULT+=("$SRC/VaultFormat.swift")
swiftc -O -swift-version 5 -module-cache-path "$PWD/.module-cache" -target arm64-apple-macos14.0 \
  -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker 26.5 "${ARGS[@]}" \
  "${VAULT[@]}" "$SRC/NoteStore.swift" "$SRC/EditorStyle.swift" "$SRC/NoteEditor.swift" bench.swift -o "$OUT"
