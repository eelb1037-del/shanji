#!/usr/bin/env bash
# 把同步服务端部署到 aliyun-sh（47.103.30.185）。在 Mac 上运行：
#   sync-server/deploy/deploy.sh            部署 / 更新代码并重启服务
#   sync-server/deploy/deploy.sh --caddy    另外把 Caddy 的 8446 站点段加进 Caddyfile 并放行端口（改一次即可）
#
# 备份不在本脚本里：aliyun-sh 的 /usr/local/sbin/sh-backup-export.sh 会快照 data/shanji-sync.db，
# M8 每天 04:00 的 kopia-snapshot 拉走并加密推到 NAS（见 deploy/README.md）
#
# 做法：rsync 代码到 ~/services/shanji-sync；远端安装官方 Node 预编译包（核对 sha256）、生成 Token（只在第一次）、
# 装 systemd --user 服务并启动。改 Caddy / ufw 需要 sudo（这台机器 sudo 免密），其它都在用户目录里。
#
# 这台机器的 ufw 对 22 端口限流（每 30 秒 6 次连接），所以整个脚本只连两次：rsync 一次、ssh 一次。
set -euo pipefail

HOST="${SHANJI_SYNC_HOST:-eelb1037@47.103.30.185}"
PUBLIC_IP=47.103.30.185
REMOTE_DIR=/home/eelb1037/services/shanji-sync
PORT=8446          # Caddy 对外的端口
INTERNAL_PORT=8097  # 后端监听的回环端口。必须和对外端口不同，否则 Caddy 和后端抢同一个端口
NODE_VERSION=v24.24.0
NODE_SHA256=e18f625c59096773a08eabc889e41a9b44a265478ca3ad36441b66f8216dde17   # nodejs.org 官方 SHASUMS256.txt 里的 linux-x64 包

HERE="$(cd "$(dirname "$0")/.." && pwd)"
WITH_CADDY=0
[ "${1:-}" = "--caddy" ] && WITH_CADDY=1

echo "==> 同步代码到 ${HOST}:${REMOTE_DIR}（第 1 次连接）"
rsync -az --exclude 'data/' --exclude 'env' --exclude 'node/' --exclude '.DS_Store' \
  --rsync-path="mkdir -p ${REMOTE_DIR}/data && rsync" \
  "${HERE}/" "${HOST}:${REMOTE_DIR}/"

echo "==> 远端：安装 Node、准备 Token、启动服务、自检（第 2 次连接）"
ssh "$HOST" bash -s <<EOF
set -euo pipefail
# ssh 进来的是非登录 shell，systemctl --user 找不到用户的 bus
export XDG_RUNTIME_DIR="/run/user/\$(id -u)"
cd ${REMOTE_DIR}

echo "-- Node"
if [ -x node/bin/node ] && [ "\$(node/bin/node --version)" = "${NODE_VERSION}" ]; then
  echo "已安装 \$(node/bin/node --version)"
else
  tmp=\$(mktemp -d); trap 'rm -rf "\$tmp"' EXIT
  curl -fsSL -o "\$tmp/node.tar.xz" "https://nodejs.org/dist/${NODE_VERSION}/node-${NODE_VERSION}-linux-x64.tar.xz"
  echo "${NODE_SHA256}  \$tmp/node.tar.xz" | sha256sum -c - >/dev/null
  rm -rf node.new && mkdir node.new
  tar -xJf "\$tmp/node.tar.xz" -C node.new --strip-components=1
  rm -rf node && mv node.new node
  echo "已安装 \$(node/bin/node --version)（sha256 已核对）"
fi

echo "-- Token"
if [ ! -f env ]; then
  umask 077
  printf 'SHANJI_SYNC_TOKEN=%s\nSHANJI_SYNC_HOST=127.0.0.1\nSHANJI_SYNC_PORT=%s\n' "\$(openssl rand -hex 32)" "${INTERNAL_PORT}" > env
  echo "已生成新的 Token（${REMOTE_DIR}/env，权限 600）"
else
  chmod 600 env
  # 端口改过的话更新 env 里的那一行，Token 不动
  sed -i 's/^SHANJI_SYNC_PORT=.*/SHANJI_SYNC_PORT=${INTERNAL_PORT}/' env
  echo "Token 已存在，保留"
fi

echo "-- systemd --user"
mkdir -p ~/.config/systemd/user
cp deploy/shanji-sync.service ~/.config/systemd/user/shanji-sync.service
if [ "\$(loginctl show-user "\$USER" -p Linger 2>/dev/null)" != "Linger=yes" ]; then
  sudo -n loginctl enable-linger "\$USER" && echo "已开启 linger（用户服务开机自启）"
fi
systemctl --user daemon-reload
systemctl --user enable shanji-sync.service >/dev/null 2>&1 || true
systemctl --user restart shanji-sync.service

echo "-- 自检"
. ./env
code=""
for i in 1 2 3 4 5 6 7 8 9 10; do
  code=\$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer \$SHANJI_SYNC_TOKEN" http://127.0.0.1:${INTERNAL_PORT}/api/v1/health || true)
  [ "\$code" = "200" ] && break
  sleep 0.5
done
echo "服务状态: \$(systemctl --user is-active shanji-sync.service)   health → HTTP \${code:-无响应}"
echo "监听: \$(ss -ltn | grep ':${INTERNAL_PORT} ' | awk '{print \$4}')"
if [ "\$code" != "200" ]; then
  echo "服务没起来，日志："; journalctl --user -u shanji-sync -n 20 --no-pager; exit 1
fi

if [ "${WITH_CADDY}" = "1" ]; then
  echo "-- Caddy + ufw"
  # 幂等：先删掉已有的 shanji-sync 站点段（从注释行到随后的那个顶层 "}"），再追加当前的版本。
  # 改了站点段的写法后重跑这个脚本就能更新，不会出现「已有所以不添加」导致新配置进不去
  sudo -n cp /etc/caddy/Caddyfile /etc/caddy/Caddyfile.bak-\$(date +%Y%m%d-%H%M%S)
  sudo -n python3 -I deploy/strip-caddy-site.py /etc/caddy/Caddyfile
    sudo -n tee -a /etc/caddy/Caddyfile >/dev/null <<'CADDY'

# 闪记跨端同步（shanji-sync）。后端只监听 127.0.0.1:${INTERNAL_PORT}；TLS 由 Caddy 用 ACME 短期 IP 证书终止
https://${PUBLIC_IP}:8446 {
	tls {
		issuer acme {
			profile shortlived
			disable_tlsalpn_challenge
		}
	}

	encode zstd gzip

	header {
		Strict-Transport-Security "max-age=31536000"
		X-Content-Type-Options nosniff
		-Server
	}

	# 只放行同步接口；其它路径在这里就 404，不转到后端
	@allowed path /api/v1/health /api/v1/changes /api/v1/push
	handle @allowed {
		reverse_proxy 127.0.0.1:${INTERNAL_PORT}
	}
	handle {
		respond 404
	}
}
CADDY
    echo "已写入 Caddy 站点段（原文件备份为 Caddyfile.bak-*）"
  # restart 前的两道检查，任一不过就还原备份、不碰 Caddy：
  # 1) 对外端口不能被 Caddy 以外的进程占着（caddy validate 不会实际绑定端口，查不出这个；
  #    上一次就是后端占了 8446 导致 Caddy 起不来）。Caddy 自己在监听是正常的（上一次部署启用的）
  # 末尾 || true 不能省：8446 上只有 Caddy 时 grep -v caddy 没有输出、退出码 1，set -e + pipefail 会让脚本死在这里
  HELD_BY=\$(sudo -n ss -ltnp | grep -E '[:.]${PORT} ' | grep -o 'users:(("[^"]*"' | grep -o '"[^"]*"' | tr -d '"' | sort -u | grep -v -x caddy | tr '\n' ' ' || true)
  if [ -n "\$HELD_BY" ]; then
    echo "!!! 对外端口 ${PORT} 被 Caddy 以外的进程占着：\$HELD_BY。不动 Caddy"
    BACKUP=\$(sudo -n ls -1t /etc/caddy/Caddyfile.bak-* | head -1); sudo -n cp "\$BACKUP" /etc/caddy/Caddyfile
    echo "已还原 Caddyfile"; exit 1
  fi
  # 2) 配置本身要合法
  if ! sudo -n caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
    echo "!!! Caddyfile 校验失败，不动 Caddy"
    BACKUP=\$(sudo -n ls -1t /etc/caddy/Caddyfile.bak-* | head -1); sudo -n cp "\$BACKUP" /etc/caddy/Caddyfile
    echo "已还原 Caddyfile。检查：sudo caddy validate --config /etc/caddy/Caddyfile"; exit 1
  fi
  # 这台机器的 Caddyfile 开头是 admin off：reload 推不进新配置，只能 restart（其它站点会中断一两秒）。
  # restart 后多等几秒再确认：没起来（或者起来了但老端口没回来）就用备份还原再 restart，保证原有服务回来
  sudo -n systemctl restart caddy || true
  sleep 5
  if [ "\$(systemctl is-active caddy)" != "active" ] || ! ss -ltn | awk '{print \$4}' | grep -q -E '[:.]'"${PORT}"'\$'; then
    echo "!!! Caddy 重启后没有正常监听，正在用备份还原"
    BACKUP=\$(sudo -n ls -1t /etc/caddy/Caddyfile.bak-* | head -1); sudo -n cp "\$BACKUP" /etc/caddy/Caddyfile
    sudo -n systemctl restart caddy; sleep 4
    echo "还原后 Caddy: \$(systemctl is-active caddy)。原有服务应该恢复了；同步入口没有启用"
    exit 1
  fi
  echo "Caddy 已重启（新配置生效）"
  sudo -n ufw allow ${PORT}/tcp comment 'shanji-sync' >/dev/null && echo "ufw 已放行 ${PORT}/tcp"
fi
EOF

echo "✅ 部署完成。公网入口：https://${PUBLIC_IP}:${PORT}$([ "${WITH_CADDY}" = "1" ] || echo '（还没配 Caddy，目前只有服务器本机能访问；加 --caddy 配置公网入口）')"
