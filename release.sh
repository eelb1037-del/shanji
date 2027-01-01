#!/bin/bash
# release.sh — 一条命令发版:同步源码版本号 → 测试 → 构建 → zip → tag → 推送 → GitHub Release(挂 zip)
# 用法: ./release.sh vX.Y.Z
#       RELEASE_NOTES=说明.md ./release.sh vX.Y.Z   用自己写好的更新说明(默认按上一个标签以来的提交生成)
#
# 中途失败(断网、gh 报错)直接重跑同一条命令:已经做完的步骤(版本号提交、标签、推送)会跳过,
# Release 建了但没传上附件就补传;已经发好的不再动
set -euo pipefail

VER="${1:-}"
if ! [[ "$VER" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "用法: ./release.sh vX.Y.Z"
  exit 1
fi
NUM="${VER#v}"
# 自己写的更新说明:相对路径按调用时所在的目录找(下面会 cd 进仓库目录),绝对路径原样用。
# 判断是不是绝对路径要用 case 的模式匹配;在 [ ] 里写 != "/*" 是按字面比较,永远成立,
# 绝对路径也会被拼上当前目录(2026-12 发 v0.3.4 时踩到)
NOTES_SRC="${RELEASE_NOTES:-}"
case "$NOTES_SRC" in
  "") ;;
  /*) ;;
  *) NOTES_SRC="$PWD/$NOTES_SRC" ;;
esac
cd "$(dirname "$0")"

APP="build/闪记.app"
PLIST="$APP/Contents/Info.plist"
PB=/usr/libexec/PlistBuddy

# ---------- 前置检查(都在动手之前:这时候拒绝,什么都没改) ----------
command -v gh >/dev/null || { echo "❌ 需要 gh CLI"; exit 1; }
if [ -n "$NOTES_SRC" ] && [ ! -f "$NOTES_SRC" ]; then
  echo "❌ RELEASE_NOTES 指的文件不存在:$NOTES_SRC"
  exit 1
fi
git fetch --tags --quiet
if [ -n "$(git status --porcelain)" ]; then
  echo "❌ 有未提交的改动,先 commit 再发版"
  exit 1
fi
# 重跑时标签可能已经打了一半:本地或远端的标签只要存在,就必须指向当前提交,否则打出来的包和标签对不上
HEAD_COMMIT=$(git rev-parse HEAD)
TAG_COMMIT=$(git rev-parse -q --verify "refs/tags/$VER^{commit}" 2>/dev/null || true)
# 远端标签不在 refs/remotes/origin/ 下(那是分支命名空间),直接查 origin 的 refs/tags
REMOTE_TAG_COMMIT=$(git ls-remote --tags origin "refs/tags/$VER^{}" "refs/tags/$VER" 2>/dev/null | awk 'NR==1{first=$1} /\^\{\}$/{peeled=$1} END{print (peeled ? peeled : first)}')
for c in "$TAG_COMMIT" "$REMOTE_TAG_COMMIT"; do
  if [ -n "$c" ] && [ "$c" != "$HEAD_COMMIT" ]; then
    echo "❌ 标签 $VER 已经存在,指向的是另一个提交($(git log -1 --format='%h %s' "$c"))。换一个版本号,或者先回到那个提交"
    exit 1
  fi
done
SRC_VER=$("$PB" -c 'Print :CFBundleShortVersionString' Info.plist)
PKG_VER=$(node -p "require('./package.json').version")
# package-lock.json 里也有两处版本号(根的 version 和 packages[""].version)。npm 不会因为 package.json 改了 version 就去动它,
# 得跟着一起改。LOCK_VER 记成「根版本 packages[\"\"] 版本」:没有 lock 文件就留空;有 lock 但结构或排版不认识就记成 ?(下面拒绝)
LOCK_VER=""
if [ -f package-lock.json ]; then
  # 只改两处版本号、其余字节不动的做法,前提是文件就是 npm 写出来的样子(2 空格缩进、末尾换行),重新序列化后逐字节相同
  LOCK_VER=$(node -e "
const fs = require('fs');
const text = fs.readFileSync('package-lock.json', 'utf8');
const lock = JSON.parse(text);
const plain = lock.packages && lock.packages[''] && typeof lock.version === 'string'
  && JSON.stringify(lock, null, 2) + '\n' === text;
process.stdout.write(plain ? lock.version + ' ' + lock.packages[''].version : '?');
") || { echo "❌ package-lock.json 读不出来(不是合法 JSON?)"; exit 1; }
fi
if [ "$LOCK_VER" = "?" ]; then
  echo "❌ package-lock.json 不是 npm 的标准格式(或缺 packages[\"\"].version),不自动改。先跑一次 npm install 重新生成 lock"
  exit 1
fi
if [ "$SRC_VER" != "$NUM" ] || [ "$PKG_VER" != "$NUM" ] || { [ -n "$LOCK_VER" ] && [ "$LOCK_VER" != "$NUM $NUM" ]; }; then
  if [ -n "$TAG_COMMIT$REMOTE_TAG_COMMIT" ]; then
    echo "❌ 标签 $VER 已经指向当前提交,但源码里的版本号是 Info.plist=$SRC_VER / package.json=$PKG_VER / package-lock.json=${LOCK_VER:-无}:这个标签不是发 $NUM 用的"
    exit 1
  fi
  # 三处的版本号一起升:Info.plist 是 Mac 的,package.json 是鸿蒙侧的唯一来源(HAP 构建时从它同步 versionName / versionCode),
  # package-lock.json 是 npm 的。以前只升 Info.plist:package.json 停在旧版本,按标签打 HAP 会得到旧版本号;lock 则从来没跟过
  "$PB" -c "Set :CFBundleShortVersionString $NUM" Info.plist
  node -e "
const fs = require('fs');
const file = 'package.json';
const text = fs.readFileSync(file, 'utf8');
const pkg = JSON.parse(text);
pkg.version = process.argv[1];
// 只动 version 那一行,其余字节原样保留(缩进、换行、字段顺序)
const out = text.replace(/(\"version\"\s*:\s*\")([^\"]+)(\")/, (m, a, old, b) => old === pkg.version ? m : a + pkg.version + b);
fs.writeFileSync(file, out);
" "$NUM"
  node -p "require('./package.json').version" | grep -qx "$NUM" || { echo "❌ package.json 的 version 没有改成 $NUM"; exit 1; }
  COMMIT_PATHS=(Info.plist package.json)
  if [ -n "$LOCK_VER" ]; then
    node -e "
const fs = require('fs');
const lock = JSON.parse(fs.readFileSync('package-lock.json', 'utf8'));
lock.version = process.argv[1];
lock.packages[''].version = process.argv[1];
// 格式前面已经核对过是 npm 的标准排版,这样写出来只有那两行版本号不同
fs.writeFileSync('package-lock.json', JSON.stringify(lock, null, 2) + '\n');
" "$NUM"
    node -p "const l = require('./package-lock.json'); l.version + ' ' + l.packages[''].version" | grep -qx "$NUM $NUM" \
      || { echo "❌ package-lock.json 的版本号没有改成 $NUM"; exit 1; }
    COMMIT_PATHS+=(package-lock.json)
  fi
  # 同步 HAP 的版本元数据(app.json5 / oh-package.json5 / NativeBridge)
  node harmony/scripts/sync-version.mjs
  git commit --quiet -m "build: 源码版本号同步为 $NUM" -- "${COMMIT_PATHS[@]}" harmony/AppScope/app.json5 harmony/oh-package.json5 harmony/entry/src/main/ets/bridge/NativeBridge.ets
  echo "已提交版本号:Info.plist $SRC_VER / package.json $PKG_VER${LOCK_VER:+ / package-lock.json ${LOCK_VER% *}} → $NUM"
fi

echo "▶ 1/5 逻辑测试"
./test.sh

echo "▶ 2/5 构建 .app"
./build.sh
BUILT_VER=$("$PB" -c 'Print :CFBundleShortVersionString' "$PLIST")
if [ "$BUILT_VER" != "$NUM" ]; then
  echo "❌ 打包产物的版本号是 $BUILT_VER,不是 $NUM"
  exit 1
fi
# 构建号(提交数)只写进打包产物,源码里的 CFBundleVersion 保持 1,工作树保持干净
BUILD_NUM=$(git rev-list --count HEAD)
"$PB" -c "Set :CFBundleVersion $BUILD_NUM" "$PLIST"
# plist 变更后需重新签名(与 build.sh 相同的 designated requirement),签完校验一遍
codesign --force --sign - --requirements '=designated => identifier "com.shanji.app"' "$APP"
codesign --verify --deep --strict "$APP"

echo "▶ 3/5 打包 zip"
ZIP="build/Shanji-${VER}-macOS.zip"
rm -f "$ZIP"
(cd build && zip -qry "$(basename "$ZIP")" 闪记.app)

echo "▶ 4/5 打标签并推送"
if [ -z "$TAG_COMMIT" ]; then
  git tag "$VER"
fi
git push origin HEAD
if [ -z "$REMOTE_TAG_COMMIT" ]; then
  git push origin "$VER"
fi

echo "▶ 5/5 GitHub Release"
NOTES=$(mktemp)
trap 'rm -f "$NOTES"' EXIT
if [ -n "$NOTES_SRC" ]; then
  cp "$NOTES_SRC" "$NOTES"
else
  # 只列提交,不列 PR(--generate-notes 只列 PR,这个仓库没有 PR)。版本号提交不算用户可见的变更
  PREV=$(git tag --list 'v*' --sort=-v:refname | grep -vx "$VER" | head -1 || true)
  REPO_SLUG=$(git remote get-url origin | sed -E 's#^(https?://|git@)[^:/]+[:/]##; s#\.git$##')
  if [ -n "$PREV" ]; then
    COUNT=$(git log --no-merges --invert-grep --grep='源码.*版本号同步为' --format='%h' "$PREV..HEAD" | wc -l | tr -d ' ')
    {
      echo "自 $PREV 以来的 $COUNT 个提交:"
      echo
      git log --no-merges --invert-grep --grep='源码.*版本号同步为' --format='- %s' "$PREV..HEAD"
      echo
      echo "**完整变更**:https://github.com/$REPO_SLUG/compare/$PREV...$VER"
    } > "$NOTES"
  else
    echo "首个版本。" > "$NOTES"
    git log --no-merges --invert-grep --grep='源码.*版本号同步为' --format='- %s' >> "$NOTES"
  fi
fi
ZIP_NAME=$(basename "$ZIP")
if gh release view "$VER" >/dev/null 2>&1; then
  if gh release view "$VER" --json assets --jq '.assets[].name' | grep -qx "$ZIP_NAME"; then
    # 已经发好了。不再上传、不改说明:说明可能在网页上手改过
    echo "Release $VER 已经带着 $ZIP_NAME,不用再传"
  else
    gh release upload "$VER" "$ZIP" --clobber
    gh release edit "$VER" --notes-file "$NOTES"
    echo "Release 之前没传上附件:已补传,并更新说明"
  fi
else
  gh release create "$VER" "$ZIP" \
    --title "闪记 $VER" \
    --notes-file "$NOTES" \
    --verify-tag \
    --latest
fi

echo "✅ 发版完成:$(gh release view "$VER" --json url --jq .url)"
