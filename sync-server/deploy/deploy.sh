#!/usr/bin/env bash
# 把同步服务端部署到 aliyun-sh（47.103.30.185）。在 Mac 上运行：
#   sync-server/deploy/deploy.sh            部署 / 更新代码并重启服务
#   sync-server/deploy/deploy.sh --caddy    另外把 Caddy 的 8446 站点段加进 Caddyfile 并放行端口（改一次即可）
#
# 做法：rsync 代码到 ~/services/shanji-sync；远端安装官方 Node 预编译包（核对 sha256）、生成 Token（只在第一次）、
# 装 systemd --user 服务并启动。改 Caddy / ufw 需要 sudo（这台机器 sudo 免密），其它都在用户目录里。
#
# 这台机器的 ufw 对 22 端口限流（每 30 秒 6 次连接），所以整个脚本只连两次：rsync 一次、ssh 一次。
set -euo pipefail

HOST="${SHANJI_SYNC_HOST:-eelb1037@47.103.30.185}"
PUBLIC_IP=47.103.30.185
REMOTE_DIR=/home/eelb1037/services/shanji-sync
PORT=8446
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
  printf 'SHANJI_SYNC_TOKEN=%s\nSHANJI_SYNC_HOST=127.0.0.1\nSHANJI_SYNC_PORT=%s\n' "\$(openssl rand -hex 32)" "${PORT}" > env
  echo "已生成新的 Token（${REMOTE_DIR}/env，权限 600）"
else
  chmod 600 env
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
  code=\$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer \$SHANJI_SYNC_TOKEN" http://127.0.0.1:${PORT}/api/v1/health || true)
  [ "\$code" = "200" ] && break
  sleep 0.5
done
echo "服务状态: \$(systemctl --user is-active shanji-sync.service)   health → HTTP \${code:-无响应}"
echo "监听: \$(ss -ltn | grep ':${PORT} ' | awk '{print \$4}')"
if [ "\$code" != "200" ]; then
  echo "服务没起来，日志："; journalctl --user -u shanji-sync -n 20 --no-pager; exit 1
fi

if [ "${WITH_CADDY}" = "1" ]; then
  echo "-- Caddy + ufw"
  if grep -q "shanji-sync\\|:8446" /etc/caddy/Caddyfile 2>/dev/null; then
    echo "Caddyfile 里已经有 8446 的站点段，不重复添加"
  else
    sudo -n cp /etc/caddy/Caddyfile /etc/caddy/Caddyfile.bak-\$(date +%Y%m%d-%H%M%S)
    sudo -n tee -a /etc/caddy/Caddyfile >/dev/null <<'CADDY'

# 闪记跨端同步（shanji-sync）。后端只监听 127.0.0.1:8446；TLS 由 Caddy 用 ACME 短期 IP 证书终止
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

		reverse_proxy 127.0.0.1:8446
	}
CADDY
    echo "已追加 Caddy 站点段（原文件备份为 Caddyfile.bak-*）"
  fi
  if sudo -n caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
    sudo -n systemctl reload caddy && echo "Caddy 已重载"
  else
    echo "!!! Caddyfile 校验失败，Caddy 没有重载。用备份恢复：sudo cp /etc/caddy/Caddyfile.bak-* /etc/caddy/Caddyfile"
    exit 1
  fi
  sudo -n ufw allow ${PORT}/tcp comment 'shanji-sync' >/dev/null && echo "ufw 已放行 ${PORT}/tcp"
fi
EOF

echo "✅ 部署完成。公网入口：https://${PUBLIC_IP}:${PORT}$([ "${WITH_CADDY}" = "1" ] || echo '（还没配 Caddy，目前只有服务器本机能访问；加 --caddy 配置公网入口）')"
