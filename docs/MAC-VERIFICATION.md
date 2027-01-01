# 闪记 Shanji：Mac 后续验证清单

> 目标提交：`ce93ced feat: migrate notes to Shanji Vault v1`。

> **状态（2026-12-31）：本清单已在 Mac 上执行完毕，v0.3.6 已发布。** 下文保留作记录，其中的「先不要发布」是针对验证之前说的。
>
> - 自动化：`./test.sh` 296 项 + 类型检查通过；`npm run test:harmony` 26 项通过；`./build.sh` 通过。
> - 真实笔记库的副本上：只读打开不改任何文件、不生成清单；编辑旧笔记 ID 与文件名不变；新建并改名后 ID 不变，重启后可找回，置顶和上次选中都在；更新版本的清单被拒绝。
> - 真实笔记库上：新版打开后库与备份逐字节一致（只读打开）。**「新建 → 改名 → 重启」没有在真实库上做**，只在副本上验证过——界面操作需要人工，或参考上面副本上的结果。
>
> 验证之后修掉的问题（都不在本文档的检查范围内）：HAP 会删掉共享库里 macOS 笔记的置顶；大写扩展名的文件会卡死整个清单的写出；`release.sh` 不升 `package.json` 导致 HAP 版本号落后。详见 `git log`。

## 本轮主要改动总结

### Vault 规范与共享实现

- 新增 `docs/data-format.md`、manifest/pins/settings JSON Schema、golden fixtures 和共享 `vault.mjs`。
- 定义 Shanji Vault v1：正文仍是 UTF-8 纯文本/Markdown，`.shanji.json` 将稳定 `noteId` 与可变 `file` 分离。
- macOS 继续自动处理 `.md`；HAP 继续只自动加载、新建和导入 `.txt`，没有统一成同一种扩展名。
- HAP 文本写入改为同目录唯一临时文件、完整写入、`fsyncSync` 和 `renameSync`，失败保留旧文件。

### macOS Swift 数据层

- 新增 `VaultFormat.swift`，接入 `NoteStore.swift`；v0 无清单按旧文件名 stem 读取，v1 按 ID 映射文件。
- 新笔记分配 ULID；首次按标题重命名只更新 `file`，不改变 `Note.id`、`.history/<noteId>`、置顶或 `shanji.lastSelected`。
- 标题、摘要、标签仍从正文派生；旧数据 `createdAt` 未知写 `null`，不把 mtime 当创建时间。
- 清单和置顶使用 Swift 原子写；清单失败会阻止成功状态，并尽力回滚正文与文件移动。
- 保存前检查 ID/file 映射和正文基线，避免覆盖外部并发修改；保留另一平台 `.txt` 记录及合法未知字段。
- 修复 `JSONSerialization` 的 `NSNumber` 数字 1 被 `is Bool` 误判的问题，同时保持原有目录错误横幅文案兼容。

### HarmonyOS HAP

- 使用共享清单和稳定 ID，旧 `localStorage` 绝对路径置顶安全转换为 `noteId`。
- 新建、欢迎笔记和导入正文均登记清单；导入 `.txt` 复制到正式笔记库，不再直接编辑 `imports/` 临时路径。
- `.shanji.json` 与 `.pins.json` 复用原生原子写，写失败不显示成功。
- 保存前检查 ID/file 映射及正文基线；清单失败尽力回滚正文，未登记正文保留供下次扫描恢复。
- 相同 mtime 时使用 `noteId` 作为确定性的次级排序键。

### 已完成验证

- HAP：26 项测试通过，构建、测试签名、安装和启动正常；现有库启动时保持 v0，不强制生成清单。
- GitHub macOS CI `52927628780`：全部 Swift 数据层/编辑器行为测试、应用类型检查、HarmonyOS/Schema 测试和 `闪记.app` 构建通过。
- 本轮提交已整理为 `ce93ced`，不包含中间 CI 调试提交；未改发布版本号、未创建 Release。

## 1. 拉取代码

```bash
cd shanji
git fetch origin --tags
git switch main
git pull --ff-only origin main
git log -3 --oneline
```

应看到本轮提交：

```text
ce93ced feat: migrate notes to Shanji Vault v1
34055b5 fix: make HarmonyOS note writes atomic
5721d26 docs: define Shanji Vault data format v1
```

若 Mac 上有未提交改动，先保存到单独提交或 stash，不要直接覆盖。

## 2. 备份真实笔记库

默认库位于 `~/Documents/闪记`。若使用过自定义目录，改为备份实际的自定义目录：

```bash
STAMP=$(date +%Y%m%d-%H%M%S)
cp -R "$HOME/Documents/闪记" "$HOME/Desktop/闪记-before-vault-$STAMP"
```

备份中应包含：

```text
*.md
.pins.json
.history/
.assets/
.seeded
```

测试过程中若发现笔记、历史或置顶异常，先停止应用并保留备份，不要继续反复保存或删除。

## 3. 完整自动测试和构建

在 Apple Silicon Mac 上执行：

```bash
npm ci --ignore-scripts
./test.sh
npm run test:harmony
./build.sh
```

重点确认：

- Swift 数据层、编辑器行为和整个应用类型检查全部通过。
- Vault v0/v1、首次重命名稳定 ID、历史/置顶恢复、future 版本拒绝覆盖、清单/置顶写失败回滚通过。
- `npm run test:harmony` 中的共享 fixtures 和 JSON Schema 校验通过。
- 成功生成 `build/闪记.app`。

## 4. 旧笔记库迁移验证

打开构建应用：

```bash
open build/闪记.app
```

### 首次启动

1. 原来的 `.md` 笔记全部可见，正文、标题摘要和标签正常。
2. `.history/<旧文件名>/` 中的旧快照仍能查看和恢复。
3. `.pins.json` 对应的旧置顶仍有效。
4. 只启动和阅读时，不要求立即生成 `.shanji.json`；v0 应保持只读兼容。（实测：只读打开后库与备份逐字节一致。）

### 新建、保存与重命名

1. 新建一篇“未命名”笔记，输入一个新标题和正文并保存。
2. 文件名应按现有规则变为人类可读标题名。
3. 但 `.shanji.json` 中这篇笔记的 `noteId` 必须保持不变，`file` 变为新文件名。
4. 历史目录仍使用原来的 `noteId`，旧置顶和 `shanji.lastSelected` 不随文件名改变。
5. 重启应用后仍能选中同一篇，正文和历史没有复制成两条笔记。

### 清单内容

正常保存、置顶或新建后，应生成类似：

```json
{
  "schemaVersion": 1,
  "notes": {
    "旧笔记": {
      "file": "旧笔记.md",
      "createdAt": null
    },
    "新分配的ULID": {
      "file": "新标题.md",
      "createdAt": 1760000000000
    }
  }
}
```

检查：

- legacy 文件名 stem 可以保留为旧 ID。
- 真实创建时间未知的旧笔记必须是 `createdAt: null`，不能把 mtime 伪装成创建时间。
- 清单里的 `.txt`（若来自 HAP）在 macOS 写回时保留，但 macOS 仍只自动加载 `.md`。
- 未登记的新 `.md` 正文会被扫描接管，不覆盖其他记录。
- `.pins.json` 保存的是 `noteId`，不是绝对路径。

## 5. 异常保护抽查（使用备份副本，不使用唯一真实笔记库）

在备份副本上验证：

- future `schemaVersion` 清单不会被当 v0 覆盖。
- 清单写失败时，新建/重命名不会显示成功，正文和文件移动会尽力回滚。
- 置顶写失败时，内存 pin 状态与磁盘保持一致。
- 保存前发现外部修改时，不覆盖外部正文。
- Swift `JSONSerialization` 的数字 `1` 能正确读取，JSON `true` 不会被当成版本 1。

## 6. HAP 与本次 Mac 验证的边界

- 本轮 HAP 已在当前 HarmonyOS 测试机完成构建、26 项测试、测试签名、安装和启动检查。
- HAP 继续只自动加载、新建和导入 `.txt`；不要为了 Mac 发版把它改成 `.md`。
- 当前 HAP 是绑定原测试机 UDID 的本地测试签名，不随 macOS Release 上传。
- HAP 的真实 UI 点击迁移、导入和重启恢复仍可作为额外人工检查，不影响这次先在 Mac 上验证 Swift 端。

## 7. 验证后再决定发布

只有上述步骤全部通过后再做：

1. 决定下一版本号（当前源码版本为 `0.3.5`，可在验证后选择 `0.3.6`）。
2. 确认 `Info.plist` 的版本策略和更新说明。
3. 在 Mac 上执行：

   ```bash
   ./release.sh vX.Y.Z
   ```

   或自定义说明：

   ```bash
   RELEASE_NOTES=说明.md ./release.sh vX.Y.Z
   ```

脚本会重新测试、构建、校验签名、打包、打标签并发布，因此不要在验证前执行。若真实笔记迁移、历史、置顶或打包验证有问题，先保留备份和失败日志，不要直接发布。
