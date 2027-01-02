#!/usr/bin/env bash
# 在 M8 上运行：把 aliyun-sh 上的闪记同步数据库拉一份到本机，保留最近 N 份。
# 走 WireGuard 隧道（10.66.66.1），不出公网。
#
#   backup-m8.sh          拉一次
#   平时由 systemd --user 的 timer 定时跑（见 shanji-sync-backup.timer / .service）
#
# 远端的 authorized_keys 给 M8 这把钥匙配了强制命令：不管请求什么，都只会做一份 SQLite 在线备份
# 快照（服务在跑也没问题）并把文件内容写到 stdout。所以这里只需要 ssh 一下、把输出存成文件。
# 专用密钥：~/.ssh/id_ed25519_shanji_backup（只在 M8 上，只对这一条命令有用）
set -euo pipefail

SSH_KEY="${HOME}/.ssh/id_ed25519_shanji_backup"
SRC="eelb1037@10.66.66.1"
DEST="${HOME}/backups/shanji-sync"
KEEP=14          # 每天一份的话保留两周

mkdir -p "$DEST"
STAMP=$(date +%Y%m%d-%H%M%S)
OUT="$DEST/shanji-sync-${STAMP}.db"
# 任何一步失败都不留半截文件
trap 'rm -f "$OUT.tmp" "$OUT.tmp-shm" "$OUT.tmp-wal"' EXIT

umask 077
ssh -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=15 -o IdentitiesOnly=yes "$SRC" backup > "$OUT.tmp"

# 校验：必须是个能打开、有 notes 表和 seq 的 sqlite 库，否则不落位。
# 备份快照是单个自包含的文件，用 immutable URI 打开：sqlite 不会在旁边生成 -wal/-shm（只读打开也会生成）
node -e "
const { DatabaseSync } = require('node:sqlite');
const { pathToFileURL } = require('node:url');
const db = new DatabaseSync(pathToFileURL(process.argv[1]).href + '?immutable=1', { readOnly: true });
const notes = db.prepare('SELECT COUNT(*) AS n FROM notes').get().n;
const seq = db.prepare(\"SELECT value FROM meta WHERE key = 'seq'\").get().value;
db.close();
console.log('notes=' + notes + ' seq=' + seq);
" "$OUT.tmp"

chmod 600 "$OUT.tmp"
mv "$OUT.tmp" "$OUT"
trap - EXIT

# 只保留最近 KEEP 份
ls -1t "$DEST"/shanji-sync-*.db 2>/dev/null | tail -n +$((KEEP + 1)) | while read -r old; do rm -f "$old"; done

echo "backup ok: $OUT ($(du -h "$OUT" | cut -f1))，共 $(ls -1 "$DEST"/shanji-sync-*.db | wc -l | tr -d ' ') 份"
