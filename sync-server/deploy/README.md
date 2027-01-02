# 闪记同步服务端：部署与备份

服务端是零依赖的 Node 24 脚本（只用 `node:sqlite` / `node:http`），跑在 aliyun-sh（阿里云 ECS，公网 `47.103.30.185`）。
TLS 由同机的 Caddy 终止；备份走 M8 → NAS。

```
Mac / 鸿蒙 ──https──▶ Caddy :8446（ACME 短期 IP 证书）──▶ 127.0.0.1:8097 shanji-sync（Node）
                                                                        │
                               M8（家里）◀── WireGuard 10.66.66.x ──────────────┘
                                 │ 每天 04:00 kopia-snapshot：拉快照、加密推到 NAS
```

## 布局（aliyun-sh）

| 路径 | 内容 |
| --- | --- |
| `~/services/shanji-sync/server.mjs` `store.mjs` `history.mjs` | 服务端代码与历史回退 CLI（由 `deploy.sh` rsync 上来，不要手改） |
| `~/services/shanji-sync/node/` | 官方 Node v24 预编译包（`deploy.sh` 安装，sha256 已核对） |
| `~/services/shanji-sync/data/shanji-sync.db` | SQLite 数据库（WAL），含 `notes` / `pins` / `note_revisions`（每篇默认保留最近 50 个历史版本）。**这是唯一的数据** |
| `~/services/shanji-sync/env` | `SHANJI_SYNC_TOKEN`（64 位十六进制，`openssl rand -hex 32`）和端口。权限 600，**不进仓库、不进备份** |
| `~/.config/systemd/user/shanji-sync.service` | 用户服务，已 `enable-linger`（没登录也跑、开机自启） |

## 日常操作

```bash
# 在 Mac 上：更新代码并重启服务（不碰 Caddy）。只连两次 SSH
sync-server/deploy/deploy.sh

# 首次或改了 Caddy 站点段的写法时：额外把站点段写进 Caddyfile、放行端口、重启 Caddy
# 这台机器的 Caddyfile 开头是 admin off，改配置只能 restart（同机的其它站点会中断几秒）
sync-server/deploy/deploy.sh --caddy

# 服务器上看状态 / 日志
ssh eelb1037@47.103.30.185
export XDG_RUNTIME_DIR=/run/user/$(id -u)     # ssh 进来是非登录 shell，systemctl --user 需要这个
systemctl --user status shanji-sync
journalctl --user -u shanji-sync -n 50
. ~/services/shanji-sync/env && curl -s -H "Authorization: Bearer $SHANJI_SYNC_TOKEN" http://127.0.0.1:8097/api/v1/health
```

**注意 ufw 对 22 端口限流**（30 秒内超过 6 次连接就临时封来源 IP）。`deploy.sh` 为此只连两次；手动操作时尽量合并成一条 `ssh`，被拒了等一分钟再试，不要反复重试。

## 逐版历史与一键回退（无需停服务）

每次笔记更新或删除前，服务端会自动把旧正文归档到 `note_revisions` 表（每篇默认保留最近 **50** 版，可通过 `SHANJI_SYNC_MAX_REVISIONS` 调整，`0` 表示不裁剪）。在 `aliyun-sh` 的 `~/services/shanji-sync` 目录下可直接查看和回退：

```bash
cd ~/services/shanji-sync

# 1. 列出所有笔记（含已删除墓碑）、当前 rev 与历史版数
./node/bin/node history.mjs list

# 2. 查看某篇笔记的全部版本
./node/bin/node history.mjs log <noteId>

# 3. 预览指定历史版本的完整正文（只读）
./node/bin/node history.mjs show <noteId> <rev>

# 4. 一键回退到指定历史版本（支持先加 --dry-run 预演）
./node/bin/node history.mjs restore <noteId> <rev>
```

回退采用**向前发布新版本**（先归档当前版，再以 `rev + 1` 和新 `seq` 写入）：
- **已删除的笔记**可以直接复活；
- **回退本身也可撤销**（回退前的当前版会先存入 `note_revisions`）；
- **Mac 和鸿蒙无需任何操作**，下一轮同步（30 秒内或切回前台）会自动拉取回退后的正文。

## 公网入口（Caddy）

`deploy.sh --caddy` 做的事：

1. 备份 `/etc/caddy/Caddyfile` 到 `Caddyfile.bak-<时间>`，用 `strip-caddy-site.py` 删掉旧的 shanji-sync 站点段（幂等），追加当前的
2. 确认对外端口 `8446` 没被 **Caddy 以外**的进程占着（`caddy validate` 不会实际绑定端口，查不出这种冲突）
3. `caddy validate`；不过就还原备份、不碰 Caddy
4. `systemctl restart caddy`，5 秒后确认 Caddy 在跑且 8446 在监听；否则用备份还原再 restart
5. `ufw allow 8446/tcp`

站点段只转发 `/api/v1/health`、`/api/v1/changes`、`/api/v1/push`，其它路径在 Caddy 这层 404。
证书是 Let's Encrypt 的短期 IP 证书（`profile shortlived`，6 天有效，Caddy 自动续），**不需要自签名，客户端也不用固定指纹**。

**阿里云安全组**要在控制台单独放行 `8446/tcp` 入方向——机器里的 ufw 放行了不等于云安全组放行了。服务器自己连自己的公网 IP 都不通、Caddy 没有任何访问记录，就是安全组没开。

备案完成后换成域名：把 Caddyfile 站点段的 `https://47.103.30.185:8446` 改成域名、去掉 `issuer acme { profile shortlived }` 那段即可，客户端只改服务器地址。

## 备份（并入已有的 vw 那套）

**不要另建备份机制。** shanji-sync 已经接进 M8 上现有的 `kopia-snapshot` 管线：

- **aliyun-sh** `/usr/local/sbin/sh-backup-export.sh`（root，`750`）：这是 M8 那把 `id_ed25519_sh_backup` 钥匙的强制命令。
  它对 `/opt/stacks/*` 下每个 SQLite 做在线一致性快照（Python `sqlite3.backup()` + `quick_check` + 60 秒超时，跳过 `-wal/-shm`），
  打成 tar 流输出。**已加入一段**：对 `~/services/shanji-sync/data/shanji-sync.db` 做同样的快照到 `shanji-sync/`。
  只快照数据库，**不备份 `env`**（里面是 Token）。
- **M8** `~/dockge/stacks/kopia/scripts/sync-aliyun-sh.sh`：每天 04:00 被 `run-snapshot.sh` 调用，走 WireGuard 拉上面的 tar 流，
  解到 `db-snapshots/aliyun-sh/`，原子换目录。**已加一条校验** `test -s "$STAGE/shanji-sync/shanji-sync.db"`。
  随后 Kopia 把 `db-snapshots/` 加密推到 NAS。

这两个脚本不在本仓库里（它们属于服务器本身），改动已记录在此。两台机器上都留了改前的 `.bak-<时间>` 备份。

恢复：从 NAS 或 `db-snapshots/aliyun-sh/shanji-sync/shanji-sync.db` 取文件，停服务，**同时删掉** `data/` 下的 `-wal` 和 `-shm`，再把文件放回 `data/shanji-sync.db`，启服务。
服务端从旧备份恢复后 rev 会落后于客户端，客户端 push 时会收到 `conflict` 且 `serverNote: null`，按「服务端没有这条」重新推——这是协议里设计好的路径。

## 安全边界

- 服务只监听 `127.0.0.1`。**不要改成 `0.0.0.0`**：那样 Token 和笔记正文会在服务器内网明文传输，绕过了 Caddy 的 TLS
- 所有接口（含 `/health`）都要 Bearer Token，常量时间比较；鉴权失败按客户端 IP 限流（经反代时只认来自回环地址的 `X-Forwarded-For`）
- 请求体 2 MiB、单次 push 500 条、单篇正文 512 KiB
- **笔记在服务器上是明文。** 和 Vaultwarden 不同（那个是端到端加密，服务器看不到秘密）。HTTPS + 强 Token 对日常笔记够用，
  但**密码、私钥、证件号这类东西不要记进闪记**——那些继续放 Vaultwarden。客户端加密留作后续版本
