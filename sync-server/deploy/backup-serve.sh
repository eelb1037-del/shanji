#!/usr/bin/env bash
# 给 M8 的备份专用钥匙用（aliyun-sh 上 authorized_keys 的强制命令）：做一份 SQLite 在线备份快照写到 stdout。
# 不接受客户端传来的任何参数——不管 M8 请求什么命令，sshd 都只跑这个脚本。
# 由 deploy.sh 部署；在 aliyun-sh 的 authorized_keys 里这样引用（公钥是 M8 上 ~/.ssh/id_ed25519_shanji_backup.pub）：
#   command="/home/eelb1037/services/shanji-sync/backup-serve.sh",from="10.66.66.2",no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-pty,restrict <公钥>
set -euo pipefail
cd /home/eelb1037/services/shanji-sync
f=$(mktemp data/.backup-XXXXXX.db)
trap 'rm -f "$f"' EXIT
node/bin/node backup-snapshot.mjs data/shanji-sync.db "$f" >/dev/null
cat "$f"
