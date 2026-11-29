#!/bin/bash
# release.sh — 一条命令发版:测试 → 构建 → zip → tag → 推送 → GitHub Release(挂 .app)
# 用法: ./release.sh vX.Y.Z
set -euo pipefail
cd "$(dirname "$0")"

VER="${1:-}"
if ! [[ "$VER" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "用法: ./release.sh vX.Y.Z"
  exit 1
fi

# ---------- 前置检查 ----------
command -v gh >/dev/null || { echo "❌ 需要 gh CLI"; exit 1; }
git fetch --tags --quiet
if git rev-parse -q --verify "refs/tags/$VER" >/dev/null 2>&1; then
  echo "❌ 标签 $VER 已存在,换一个版本号"
  exit 1
fi
if [ -n "$(git status --porcelain)" ]; then
  echo "❌ 有未提交的改动,先 commit 再发版"
  exit 1
fi

echo "▶ 1/5 逻辑测试"
./test.sh

echo "▶ 2/5 构建 .app"
./build.sh

# 版本号与构建号写入打包产物的 Info.plist(不碰源文件,工作树保持干净)
APP="build/闪记.app"
PLIST="$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VER#v}" "$PLIST"
BUILD_NUM=$(git rev-list --count HEAD)
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUM" "$PLIST"
# plist 变更后需重新签名
codesign --force --sign - --requirements '=designated => identifier "com.shanji.app"' "$APP"

echo "▶ 3/5 打包 zip"
ZIP="build/Shanji-${VER}-macOS.zip"
rm -f "$ZIP"
(cd build && zip -qry "$(basename "$ZIP")" 闪记.app)

echo "▶ 4/5 打标签并推送"
git tag "$VER"
git push origin HEAD
git push origin "$VER"

echo "▶ 5/5 创建 GitHub Release(自动生成更新说明)"
# tag 已在远端时(上一次 gh 失败重试)不再报错
gh release create "$VER" "$ZIP" \
  --title "闪记 $VER" \
  --generate-notes \
  --verify-tag \
  --latest

echo "✅ 发版完成:$(gh release view "$VER" --json url --jq .url)"
