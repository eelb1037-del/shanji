#!/bin/bash
# ab.sh <改动前的代码树> [轮数=3] — 把改动前后两棵代码树的基准各编译一份，交替跑 store 和 type，最后并排比较。
# 改动前的代码树用 git worktree 挪一份最省事：git worktree add ../shanji-before <提交>
# AB_OUT=<目录> 可以把每一轮的原始输出留下来（默认放在临时目录里，跑完就删）。
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OLD="$(cd "$1" && pwd)"; N="${2:-3}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/shanji-ab.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
OUT="${AB_OUT:-$WORK}"; mkdir -p "$OUT"
SRC="$OLD" bash "$HERE/build.sh" "$WORK/bench-old" >/dev/null 2>&1
bash "$HERE/build.sh" "$WORK/bench-new" >/dev/null 2>&1
for mode in store type; do
  for r in $(seq 1 "$N"); do
    "$WORK/bench-old" "$mode" > "$OUT/old-$mode-$r.log" 2>&1
    "$WORK/bench-new" "$mode" > "$OUT/new-$mode-$r.log" 2>&1
  done
done
for mode in store type; do
  echo "== ${mode}（$N 轮，各自的中位；毫秒）"
  python3 "$HERE/compare.py" 改前 "$OUT/old-$mode" 改后 "$OUT/new-$mode" "$N"
done
