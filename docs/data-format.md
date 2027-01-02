# 闪记跨平台数据格式规范：Shanji Vault v1

本文档定义 macOS Swift 与 HarmonyOS HAP 的笔记、元数据、置顶、历史和设备设置格式。机器可读 Schema 位于 `schemas/`，示例位于 `schemas/examples/`。

> **实施状态：双读与最小按需迁移源码已接入。** 没有 `.shanji.json` 时仍按 v0 读取；只在新建、导入、重命名、保存、置顶或删除等实际需要更新元数据时生成/更新 v1 清单，不批量重命名、不删除 `.txt`、不批量改写现有笔记的换行。高版本或无法解析的清单不会按 v0 覆盖。两端运行验证范围见第 12 节；不得把源码接入等同于所有设备测试已完成。

## 1. 核心原则

1. **正文保持纯文本，不改成 JSON，不强制加入 front matter。**
2. 正文统一为 UTF-8、无 BOM；写出换行使用 LF，读取兼容 LF/CRLF/CR。
3. 标题、摘要和标签继续从正文派生，不在 JSON 中重复保存，避免双源不一致。
4. **稳定 `noteId` 与文件名分离**：ID 一旦分配永不变，`file` 可以随重命名变化。
5. macOS 新笔记继续使用小写 `.md`；HarmonyOS 按当前产品约束继续只自动加载、新建和导入 `.txt`。扩展名是平台兼容策略，正文的逻辑格式相同，均为可含 Markdown 的纯文本。
6. v1 读取实现应能接受 `.md/.txt` 两种清单记录；这不等于立即改变鸿蒙“只处理 `.txt`”的现有功能。

## 2. Vault 目录

```text
<vault>/
├── .shanji.json                  # v1 根清单；不存在时按 v0
├── .pins.json                    # 置顶 noteId 数组
├── .history/<noteId>/<UTC时间戳>.md
├── .assets/                      # 正文引用的本地附件
├── .seeded                       # macOS 欢迎笔记初始化标记
├── .shanji-sync.json             # 可选：服务器同步状态，每台设备各一份，不属于可移植数据（见 sync.md）
├── <文件名>.md                   # macOS 正文
└── <文件名>.txt                  # HarmonyOS 正文
```

当前 v0 对照：

| 数据 | macOS v0 | HarmonyOS v0 |
| --- | --- | --- |
| 正文 | 根目录小写 `*.md` | 沙箱 `shanji-data/notes/*.txt` |
| 笔记 ID | 文件名去 `.md` | 完整绝对路径 |
| 置顶 | `.pins.json`，元素为文件名 ID | Web `localStorage`，元素为绝对路径 |
| 历史 | `.history/<文件名ID>/<UTC>.md` | 无 |
| 设置 | `UserDefaults` | Web `localStorage` |
| 创建时间 | 不保存 | 不保存 |
| 更新时间 | 文件 mtime | 文件 mtime，保存后前端会暂用 `Date.now()` |

## 3. 通用字段规则

1. JSON 使用 UTF-8、无 BOM、2 空格缩进，建议末尾保留一个 LF。
2. 所有 JSON 中名为 `*At` 的时间字段均为 **Unix epoch 毫秒整数（UTC）**。不知道真实创建时间时使用 `null`，不得把 mtime 伪装成创建时间。
3. 列表展示的 `updatedAt` 在 v1 仍以正文文件 mtime 为权威来源，不在清单中重复保存。
4. `schemaVersion` 是数据格式版本，与应用版本 `0.3.x` 无关。
5. 缺少 `.shanji.json` 的目录按 v0；存在更高版本清单时不得按旧格式覆盖，应只读或提示升级。
6. 未识别的普通字段应保留；非法字段不得直接让整库无法打开。
7. 清单、置顶、正文、草稿和历史写入必须采用同目录临时文件加原子替换；失败时保留旧版本并报告错误。

## 4. `.shanji.json`：根清单

Schema：`schemas/manifest-v1.schema.json`；示例：`schemas/examples/manifest-v1.json`。

```json
{
  "schemaVersion": 1,
  "notes": {
    "会议纪要": {
      "file": "会议纪要.md",
      "createdAt": null
    },
    "01ARZ3NDEKTSV4RRFFQ69G5FAV": {
      "file": "01ARZ3NDEKTSV4RRFFQ69G5FAV.txt",
      "createdAt": 1760000000000
    }
  }
}
```

### 4.1 `noteId`

- 新笔记推荐使用 26 字符 ULID；也可以在未来使用 UUID，但序列化格式必须统一记录。
- v0 迁移时允许中文等旧文件名 stem 作为 legacy ID，不要求立即重命名。
- ID 为 1～128 字符，不能包含 `/`、反斜杠或 NUL，不能是 `.`/`..`。
- ID 与标题无关；标题变化、文件改名、置顶和恢复历史都不得改变 ID。
- 发生冲突时分配新 ID，不得静默覆盖另一篇笔记。

### 4.2 笔记条目

| 字段 | 规则 |
| --- | --- |
| `file` | 必填；Vault 根目录下的相对文件名，不允许路径分隔符；v1 写出仅小写 `.md` 或 `.txt` |
| `createdAt` | 可选；非负 Unix 毫秒整数或 `null` |

清单只保存正文无法可靠表达的信息。标题、摘要、标签和修改时间不在这里重复存储。

## 5. 正文、标题与标签

### 5.1 正文

- 整个 `.md/.txt` 文件就是正文，没有 JSON 头。
- 读取时统一 CRLF/CR 为 LF；写出时使用 LF。
- 不能以 UTF-8 解码的文件必须只读并提示，不能按“空笔记”覆盖。

### 5.2 标题

目标是两端统一为：**正文第一个非空行的原始文本**；空正文显示“新笔记”。清理 Markdown 标记只用于 UI 展示时，不得改变文件名或正文。

当前 HAP 会额外清理 Markdown 标记并截断 80 个 UTF-16 码元；实现 v1 时需与 macOS 规则对齐。

### 5.3 标签

标签仍从正文派生，采用 macOS 当前规则作为 v1 候选基线：

- `#` 后 1～32 个 Unicode 字母、数字、下划线或连字符；
- 保持出现顺序并去重；
- 排除行内代码、Markdown 链接、围栏代码块和 3/6 位十六进制颜色；
- 大小写是否合并必须在实现前由共同 golden fixtures 固定，不能两端各自解释。

HAP 当前没有标签模型；这属于功能补齐，不在清单中虚构一份标签副本。

## 6. `.pins.json`：置顶

Schema：`schemas/pins-v1.schema.json`；示例：`schemas/examples/pins-v1.json`。

```json
[
  "01ARZ3NDEKTSV4RRFFQ69G5FAV",
  "会议纪要"
]
```

- 元素是 `noteId`，不是标题、绝对路径或沙箱 URI。
- 数组表示集合，不支持用户自定义顺序；写出前去重并按 ID 排序，保证结果稳定。
- 列表排序统一为：置顶优先，其余按文件 mtime 倒序；相同 mtime 时按 `noteId` 升序作为确定性的次级排序。
- 不存在的 ID 读取时忽略，下一次成功保存时清理。
- HAP 旧 `localStorage` 置顶路径必须转换为清单中的 ID，不能继续把绝对路径写入 `.pins.json`。

## 7. 历史快照

沿用 macOS 布局：

```text
.history/<noteId>/yyyy-MM-dd-HH-mm-ss-SSS.md
```

- 文件名时间使用 UTC、POSIX 语义，精确到毫秒；它表示“旧正文被存档的时间”。
- 快照是保存新正文之前的完整旧正文，不是 diff。
- 小改动距上一份快照不足 5 分钟可跳过；变化达到 300 个字符立即快照。
- 每篇最多 20 份；文件名冲突时递增 1ms。
- v1 不额外维护第二份历史索引，目录扫描就是索引。
- HAP 当前没有历史功能；实现时必须按 `noteId` 建目录，不能使用容易变化的完整路径。

## 8. 设备设置：逻辑 Schema，而非强制同一后端

Schema：`schemas/settings-v1.schema.json`；示例：`schemas/examples/settings-v1.json`。

设置是设备本地数据，不放进 Vault 同步。macOS 可继续使用 `UserDefaults`，HAP 可继续使用 `localStorage`，但字段语义统一：

| v1 字段 | 规则 |
| --- | --- |
| `schemaVersion` | 常量 1 |
| `theme` | `paper/clean/sage/mono` |
| `font` | 可选：`rounded/system/serif/mono`；HAP 无字体选择时可缺省 |
| `fontSizePx` | 13～26，显式使用像素单位 |
| `lineHeightRatio` | 1.0～2.5，行高倍率 |
| `lastSelectedNoteId` | 可选，`noteId` 或 `null` |

旧值迁移：

- `warm → paper`，`green → sage`，`dark → mono`，`clean → clean`。
- macOS `lineSpacing` 点数转换为 `lineHeightRatio = (fontSizePx + lineSpacingPx) / fontSizePx`。
- 写回 macOS 点数时使用 `lineSpacingPx = fontSizePx × (lineHeightRatio - 1)`。
- 所有载入值必须做类型、枚举和范围校验，非法值回退默认值。

`customFolder`、窗口状态、沙箱绝对路径等属于平台私有设置，不进入跨平台逻辑 Schema。

## 9. 删除、导入和草稿

- macOS 继续使用系统废纸篓；正文与历史必须作为同一逻辑笔记处理。
- HAP 若补齐恢复能力，使用应用沙箱 `.trash/<noteId>/` 保存正文、历史和 `deletedAt`，永久删除是独立操作。
- HAP 导入文件后应复制进正式笔记库并分配 `noteId`；不能只把 `imports/` 临时路径当作正式笔记。
- 草稿是设备本地恢复数据，不与共享正文混写；如增加草稿文件，至少保存 `noteId`、基线 mtime/revision、正文和 `updatedAt`，并原子写。

## 10. 原子写要求

v1 实现必须满足：

1. 在目标文件同目录创建唯一临时文件。
2. 循环写满全部字节，处理短写，关闭文件；平台支持时执行 fsync。
3. rename 原子替换目标；失败时清理临时文件并保留旧文件。
4. 不得先 `TRUNC` 再写正文或 JSON。
5. 清单与正文无法跨文件组成事务时，先写正文，再写清单；崩溃后通过扫描未登记正文进行恢复，不静默丢弃。
6. 保存失败必须保留内存草稿并向用户报告。

## 11. v0 → v1 迁移

1. 没有 `.shanji.json` 时，扫描正文建立内存中的 v0 视图。
2. macOS 旧文件名 stem 作为 legacy ID，历史和 `.pins.json` 不必立即搬迁。
3. HAP 旧 `.txt` 保留原名，以文件名 stem 作为 legacy ID；置顶绝对路径转换为该 ID。
4. 真实创建时间未知时写 `createdAt: null`。
5. 同名 ID 冲突时保留所有正文，为冲突项分配新随机 ID。
6. 迁移清单使用原子写；失败时继续只读兼容，不删除旧文件。
7. 后续保存按需写 v1，不做一次性批量重写正文或换行。

## 12. 实施状态与剩余工作

### 已实现的源码

1. `harmony/entry/src/main/resources/rawfile/www/vault.mjs`：共享纯逻辑 v0 扫描、v1 清单恢复、稳定 ULID、ID/file 分离、未登记正文接管、旧置顶绝对路径转换及确定性 JSON 序列化。`harmony/tests/fixtures/vault-cases.json` 和 `vault.test.mjs` 覆盖中文旧文件、跨平台记录、冲突 ID、库外置顶路径、未知字段保留和高版本拒绝降级。
2. HAP `app.mjs` 已使用上述清单与 ID；`.txt` 自动加载/新建/导入约束不变。旧 `localStorage` 置顶转换成 `noteId`，`.pins.json` 与 `.shanji.json` 都走 `NativeBridge.writeText` 的原生原子写；失败不会显示成功。导入和文件关联正文先复制进正式 `.txt` 笔记库再登记 ID，不再直接编辑 `imports/` 临时文件。
3. macOS `VaultFormat.swift` 与 `NoteStore.swift` 已接入相同的目录/清单语义。`Note.id`、`.history/<noteId>`、`.pins.json` 和 `shanji.lastSelected` 使用同一个稳定 ID；应用内首次按标题重命名只更新清单 `file`。新笔记分配 ULID，但 `.md` 文件名仍可为人类可读标题。清单和置顶采用 Swift 原子写。
4. `sortNotes` 的相同 mtime 次级排序改为 `noteId` 升序，HAP 不再以绝对路径作为置顶键。

### 验证边界

- `npm run test:harmony` 可直接验证共享模块、schemas 和 HAP 静态约束；这是当前迁移逻辑的自动回归入口。
- `test.swift` 已加入 v0/v1、稳定 ID、历史、跨平台记录、高版本保护等 macOS CI 用例，应用和 benchmark 的编译源列表也已包含 `VaultFormat.swift`。**在不能运行 `swiftc` 的非 macOS 环境，不得把这些用例标记为通过；必须在 macOS CI 运行 `./test.sh` 和正常构建。**
- HAP 尚需 HarmonyOS 构建及真机/模拟器 UI 回归，重点覆盖清单或置顶写失败、首次迁移、文件关联导入与重启后的 lastSelected。

### 尚未统一/不在本次最小迁移内

1. 更完整的共同 golden fixtures（空正文、CR/LF、代码标签、20/21 份历史）仍需继续补充。
2. 两端标题清理、标签模型与大小写规则尚未完全统一；不会因此在清单中虚构派生字段。
3. HAP 历史、删除恢复及 macOS/HAP 全部设备设置 Schema 映射尚未实现。
4. 外部工具绕过清单直接改名时，无法普遍安全推断新旧文件是否为同一逻辑笔记；本次只保证**应用内**重命名不改变 ID。

## 13. 校验

```bash
npm ci --ignore-scripts
npm run test:harmony
```

`harmony/tests/data-format.test.mjs` 使用 Ajv 校验 v1 示例和非法边界；GitHub CI 同步运行这些测试。
