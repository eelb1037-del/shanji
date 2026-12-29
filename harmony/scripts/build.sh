#!/bin/sh
# 从 shanji 主仓 main 直接构建本地 HarmonyOS HAP。
set -e

TOOL_ROOT="${SHANJI_HMOS_TOOL_ROOT:-${MDREADER_HMOS_TOOL_ROOT:-/data/storage/el2/base/files/cmdtools/command-line-tools}}"
if [ ! -x "$TOOL_ROOT/bin/hvigorw" ]; then
  echo "找不到 HarmonyOS Command Line Tools: $TOOL_ROOT" >&2
  exit 1
fi

PROJECT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
CORE_DIR="${SHANJI_CORE_DIR:-$PROJECT_DIR/..}"
VERSION=$(node -p "require('$CORE_DIR/package.json').version")

node "$PROJECT_DIR/scripts/sync-version.mjs"

export LD_PRELOAD="$HOME/.harmonybrew/opt/uname-is-linux/lib/libuname.so"
export JAVA_HOME="$HOME/.harmonybrew/opt/openjdk"
export DEVECO_SDK_HOME="$TOOL_ROOT/sdk"
export OHOS_SDK="$TOOL_ROOT/sdk/default/openharmony"
export PATH="$TOOL_ROOT/bin:$TOOL_ROOT/tool/node/bin:$JAVA_HOME/bin:$OHOS_SDK/toolchains/lib:$OHOS_SDK/native/build-tools/cmake/bin:$OHOS_SDK/native/llvm/bin:$PATH"

cd "$PROJECT_DIR"
hvigorw assembleHap --mode module -p product=default -p buildMode=debug --no-daemon

mkdir -p dist
cp entry/build/default/outputs/default/entry-default-unsigned.hap "dist/Shanji-${VERSION}-unsigned.hap"
echo "HAP: $PROJECT_DIR/dist/Shanji-${VERSION}-unsigned.hap"
