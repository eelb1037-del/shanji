#!/usr/bin/env bash
# 在 M8 上运行：把 aliyun-sh 上的闪记同步数据库拉一份到本机，保留最近 N 份。
# 走 WireGuard 隧道（10.66.66.1），不出公网。
#
#   backup-m8.sh          拉一次
#   平时由 systemd --user 的 timer 定时跑（见 shanji-sync-backup.timer / .service）
#
# 做法：远端用 backup-snapshot.mjs 做一份一致的快照（服务在跑也没问题），scp 回来，校验能打开后再落位。
set -euo pipefail

SRC_HOST="eelb1037@10.66.66.1"
SRC_DIR="/home/eelb1037/services/shanji-sync"
DEST="${HOME}/backups/shanji-sync"
KEEP=14          # 每天一份的话保留两周

mkdir -p "$DEST"
STAMP=$(date +%Y%m%d-%H%M%S)
OUT="$DEST/shanji-sync-${STAMP}.db"
REMOTE_TMP="$SRC_DIR/data/.backup-${STAMP}.db"

# 远端：先删上一次可能残留的临时快照，再做新的
ssh -o BatchMode=yes -o ConnectTimeout=10 "$SRC_HOST" \
  "cd '$SRC_DIR' && rm -f data/.backup-*.db && node/bin/node backup-snapshot.mjs data/shanji-sync.db '$REMOTE_TMP'"

# 拉回来
scp -q -o BatchMode=yes -o ConnectTimeout=10 "$SRC_HOST:$REMOTE_TMP" "$OUT.tmp"
ssh -o BatchMode=yes -o ConnectTimeout=10 "$SRC_HOST" "rm -f '$REMOTE_TMP'"

# 校验：必须是个能打开、有 notes 表和 seq 的 sqlite 库，否则不落位
node -e "
const { DatabaseSync } = require('node:sqlite');
const db = new DatabaseSync(process.argv[1], { readOnly: true });
const notes = db.prepare('SELECT COUNT(*) AS n FROM notes').get().n;
const seq = db.prepare(\"SELECT value FROM meta WHERE key = 'seq'\").get().value;
db.close();
console.log('notes=' + notes + ' seq=' + seq);
" "$OUT.tmp"

chmod 600 "$OUT.tmp"
mv "$OUT.tmp" "$OUT"

# 只保留最近 KEEP 份
ls -1t "$DEST"/shanji-sync-*.db 2>/dev/null | tail -n +$((KEEP + 1)) | while read -r old; do rm -f "$old"; done

echo "backup ok: $OUT ($(du -h "$OUT" | cut -f1))，共 $(ls -1 "$DEST"/shanji-sync-*.db | wc -l | tr -d ' ') 份"
