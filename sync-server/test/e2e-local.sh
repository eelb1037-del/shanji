#!/bin/sh
# Mac 真·端到端：真实 NoteStore + SyncCoordinator + URLSession → 本机临时起的真实服务端代码。
# 不碰生产服务器：随机 Token、临时数据库，跑完即删。
#
# 用法（仓库根目录）：sh sync-server/test/e2e-local.sh
# 需要：swiftc、Node 24+（node:sqlite）。
set -eu
cd "$(dirname "$0")/../.."
ROOT="$PWD"
OUT="$ROOT/build-test"
mkdir -p "$OUT"

# 1) 起服务端（进程内），等它把地址和 Token 打出来
SERVER_LOG="$(mktemp -t shanji-e2e-server)"
node sync-server/test/e2e-local-server.mjs > "$SERVER_LOG" 2>&1 &
SERVER_PID=$!
trap 'kill "$SERVER_PID" 2>/dev/null || true; rm -f "$SERVER_LOG"' EXIT
for _ in $(seq 1 100); do
  grep -q '^READY ' "$SERVER_LOG" 2>/dev/null && break
  sleep 0.1
done
URL=$(sed -n 's/^READY //p' "$SERVER_LOG" | awk '{print $1}')
TOKEN=$(sed -n 's/^READY //p' "$SERVER_LOG" | awk '{print $2}')
[ -n "$URL" ] && [ -n "$TOKEN" ] || { echo "服务端没起来："; cat "$SERVER_LOG"; exit 2; }
echo "本机服务端：$URL"

# 2) 编译驱动（和 test.sh 同一组源文件，再加 e2e-mac.swift 作为入口）
swiftc -swift-version 5 -parse-as-library -module-cache-path "$OUT/.module-cache" \
  VaultFormat.swift NoteStore.swift EditorStyle.swift NoteEditor.swift SyncEngine.swift \
  sync-server/test/e2e-mac.swift -o "$OUT/run-e2e"

# 3) 跑
SHANJI_E2E_URL="$URL" SHANJI_E2E_TOKEN="$TOKEN" "$OUT/run-e2e"
