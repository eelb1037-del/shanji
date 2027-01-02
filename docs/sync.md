# 闪记跨端同步

自托管的同步服务端，加 macOS / HarmonyOS 两个客户端。**默认关闭**：不开启就完全不联网。开启后笔记正文以**明文**存在你自己的服务器上（传输走 HTTPS）——密码、私钥、证件号这类东西继续放密码管理器，不要记进闪记。

## 组成

| 部分 | 位置 | 说明 |
| --- | --- | --- |
| 服务端 | `sync-server/` | Node 24 + `node:sqlite`（WAL），零依赖。部署与备份见 [`sync-server/deploy/README.md`](../sync-server/deploy/README.md) |
| macOS 客户端 | `SyncEngine.swift`（协议 + 计划 + 协调器）、`SyncSettings.swift`（Keychain、调度、设置界面） | Token 存 Keychain |
| HarmonyOS 纯逻辑 | `harmony/entry/src/main/resources/rawfile/www/sync.mjs` | 和 Swift 端是同一张状态矩阵，有测试逐格对照 |
| HarmonyOS I/O | `www/app.mjs` 末尾的「服务器同步」段、`NativeBridge.ets` 的 `httpRequest` / `getSyncToken` / `setSyncToken` | 页面不能直接联网（CSP `connect-src 'none'`），HTTP 走原生桥 |

## 协议 v1

所有接口都要 `Authorization: Bearer <64 位十六进制 Token>`。

| 接口 | 作用 |
| --- | --- |
| `GET /api/v1/health` | 连通性 + 服务器上笔记数 |
| `GET /api/v1/changes?since=<seq>&limit=<n>` | `seq` 之后的全局变更流，notes 和 pins 共用一个单调递增的 `seq`。**它是「每项的最新状态」，不是事件日志**：一篇笔记被改 3 次、`since` 落在中间，只会拉到最后一条 |
| `POST /api/v1/push` | `{ deviceId, notes: [...], pins: [...] }`，逐项返回 `applied` / `conflict` / `error` |

语义：

- 笔记按 `noteId` 带 `baseRev` 做乐观锁。`baseRev` 等于服务端当前 `rev` 才应用（`rev + 1`）；不等返回 `conflict`。内容完全相同的重推算 `applied`，不涨 `rev`（幂等重试）。
- 删除是墓碑（`deleted` + `deletedAt`），不物理删除；用正确的 `baseRev` 推正文可以恢复。
- 置顶按 `noteId` 各自 LWW：`updatedAt` 新的赢；同一毫秒「置顶」优先于「取消置顶」。
- 只同步 `noteId + content`，**不传扩展名**。Mac 只加载 `.md`、HAP 只加载 `.txt` 是各自的本地选择，同步不关心。
- 上限：单篇正文 512 KiB、单次 500 条、请求体 2 MiB。超过单篇上限的笔记两端都**静默不推**。

## 状态文件 `.shanji-sync.json`

放在 Vault 目录里，每台设备各一份；Mac 的备份 ZIP 已排除它。

```json
{
  "schemaVersion": 1,
  "deviceId": "…",
  "cursor": 42,
  "notes": { "<noteId>": { "rev": 4, "sha256": "…", "deleted": false, "updatedAt": 1760000000000 } },
  "pins": { "<noteId>": { "pinned": true, "updatedAt": 1760000000000 } }
}
```

`notes[<id>]` 记的是「本机最后一次确认过的服务端状态」。本地内容是否「改过」就是拿磁盘正文的哈希和它比。

## 同步计划（两端逐格一致）

每轮：扫描本地 → 拉 `changes` → 对每个 `noteId` 查表 → 另存冲突副本 → 写远端正文 → 删本地 → 应用置顶 → **状态先落盘** → 推送。

| 本地 \ 远端 | 没提 | 正文 | 墓碑 |
| --- | --- | --- | --- |
| 没有 | — | 拉下来；若本地是删过的且远端没更新，改为推墓碑 | 只记墓碑 |
| 没改 | — | 接受远端（沿用文件名） | 进废纸篓（HAP 直接删） |
| 改过 | 推 | 内容相同 → 只快进 `rev`；不同 → **冲突副本**后接远端 | **冲突副本**后删 |

三条容易踩的规则：

1. **远端 `rev` ≤ 本机已确认的 `rev`，当作「远端没提」。** 推送后 `cursor` 不前移，下一轮 `changes` 会把本机刚推的那条原样拉回来；不滤掉的话，连改两次就会把自己的回声判成冲突，最新编辑被另存成「（冲突副本）」、本体回退。
2. **本地删了、远端没更新 → 推墓碑，不复活。** 只有远端在本地删除之后又改过（`rev` 更大）才拉回来。
3. **冲突副本**是首行加「（冲突副本）」的新笔记（新 `noteId`），同一轮就以 `rev 0` 推上去，另一端也能看到。

## 触发时机

| | macOS | HarmonyOS |
| --- | --- | --- |
| 启动 | 是 | 是 |
| 切回前台 | 是（`scenePhase`） | 是（`EntryAbility.onForeground` → `window.__shanjiHapForeground()`） |
| 本地改动后 | 保存后防抖 2 秒 | 保存 / 删除 / 置顶 / 新建 / 导入后防抖 2 秒 |
| 空闲轮询 | 前台每 30 秒 | 每 30 秒；`changes` 每页 20 条（响应要整页经原生桥回传） |
| 手动 | 设置页「立即同步」 | 同左 |

连续失败后退避 5 秒 → 15 秒 → 60 秒 → 5 分钟；手动和切回前台不受退避限制。失败只在状态栏 / 设置页温和提示，不弹窗。

## 安全边界

- 后端只监听 `127.0.0.1`，公网由 Caddy 转发，且只放行 `/api/v1/health|changes|push` 三个路径；鉴权失败按 IP 限流。
- Token：macOS 存 Keychain；**HarmonyOS 存原生 `preferences`，是应用沙箱里的明文**（SDK 没有可用的加密级别）。不进笔记目录、不进 `localStorage`。
- 原生桥只允许 `https://`，或私网地址的 `http://`（局域网调试用）；公网明文一律拒绝。
- 服务端数据库随现有的 Kopia 备份一起快照（`.backup()`，不拷活的 WAL）。

## 已知限制

- 正文明文存服务器。丢 Token 等于服务器上的笔记对持 Token 者可见。
- 超过 512 KiB 的笔记不会同步，也不会提示。
- 置顶的 LWW 没有本地时间戳（`.pins.json` 只存 ID）：「本地置顶时间」取自状态文件里上次确认的时间。两端在同一个同步间隔内对同一篇的置顶做出相反操作时，结果由服务端时间决定。
- HAP 没有废纸篓：远端删除直接删本地文件（本地有未同步的改动时会先留冲突副本）。

## 测试

| 命令 | 覆盖 |
| --- | --- |
| `npm run test:harmony` | `sync.mjs` 计划矩阵；`sync-page.test.mjs` 把 `app.mjs` 整份 import 进 Node（假 DOM + 内存版原生桥），HTTP 打到进程内的真实服务端，走完启用 / 推 / 拉 / 连改两次 / 冲突 / 置顶 / 远端删除 / 断网恢复 / 本地删除 / 关闭十步；`static.test.mjs` 检查页面调用的原生方法都在 `Index.ets` 的代理名单里、元素 id 都在 `index.html` 里、原生回调页面都有定义 |
| `sh test.sh` | Swift 计划矩阵（和 JS 同一组用例）+ 协调器整轮场景（FakeServer 忠实实现回声） |
| `cd sync-server && node --test test/` | 服务端 35 项 |
| `sh sync-server/test/e2e-local.sh` | Mac 真·端到端：真实 NoteStore + URLSession → 本机临时起的真实服务端代码 |

改计划器时两端一起改，并在 `sync.test.mjs` 和 `SyncEngineTests.swift` 各加同一条用例——两端对「什么算冲突」的判定不一致，同一篇会在两端各生成一份冲突副本。

## 真机待验证（HarmonyOS）

ArkTS 能在 Mac 上编译通过（`BUILD SUCCESSFUL`，见 `harmony/README.md`），但下面这些只有真机能确认：

- `javaScriptProxy` 调 `httpRequest`、`runJavaScript` 回传结果的实际行为与单条消息大小上限
- `preferences` 里 Token 的持久化
- `onForeground` 能否在页面加载完后把通知送到
- 系统对 Let's Encrypt IP 证书的信任
