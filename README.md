<p align="center"><img src="packaging/DockIcon-512.png" width="128" alt="闪记图标"></p>

# 闪记 Shanji — 极简本地记事本（macOS 原生 / HarmonyOS）

[![CI](https://github.com/eelb1037/shanji/actions/workflows/ci.yml/badge.svg)](https://github.com/eelb1037/shanji/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/eelb1037/shanji?label=%E6%9C%80%E6%96%B0%E7%89%88)](https://github.com/eelb1037/shanji/releases)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

「最快从打开到输入」的中文记事本。无账号、无数据库、默认不联网:
**每条笔记就是你文件夹里的一个 .md 文件**,数据完全属于你。

> 可选的自托管跨端同步(macOS ↔ HarmonyOS):见 [`docs/sync.md`](docs/sync.md)。默认关闭;开启后正文以明文存在你自己的服务器上。

> CI:推送到 main 会自动跑测试并构建 .app 做验证,不保存构建产物(见 `.github/workflows/ci.yml`)。
> 下载安装包:见 [Releases](https://github.com/eelb1037/shanji/releases)。

## 安装(Release 下载)

1. 下载 `Shanji-vX.Y.Z-macOS.zip` 解压,拖入「应用程序」
2. 首次打开若提示无法验证开发者:右键 → 打开
3. 允许访问「文稿」文件夹(笔记默认存在 `~/Documents/闪记/`)

跨平台正文、稳定笔记 ID、置顶、历史和设置的 Shanji Vault v1 规范见 [`docs/data-format.md`](docs/data-format.md)，机器可读 Schema 与示例位于 `schemas/`。macOS 与 HAP 源码现已支持 v0/v1 双读和最小按需迁移：无清单的旧目录保持原文件名读取，只在元数据变更时生成/更新清单，不批量重写正文。具体验证边界与未完成功能见文档第 12 节；本轮改动总结和 Mac 后续验证步骤见 [`docs/MAC-VERIFICATION.md`](docs/MAC-VERIFICATION.md)。

## 运行

```bash
./build.sh          # 编译到 build/闪记.app
open build/闪记.app
```

首次启动 macOS 会询问访问「文稿」文件夹的权限,点允许即可。

## 数据在哪

- 笔记:`~/Documents/闪记/*.md`(纯 Markdown 文件,任何编辑器都能打开;可在「外观与设置」里改到 iCloud Drive 目录实现多机同步)
- 图片附件:`~/Documents/闪记/.assets/`(粘贴截图自动落盘并插入相对路径 Markdown)
- Vault 清单:`~/Documents/闪记/.shanji.json`(按需生成，将稳定 `noteId` 映射到可变的 `.md` 文件名；没有它时仍按旧文件名读取)
- 版本快照:`~/Documents/闪记/.history/<noteId>/`(每条最多 20 份；旧文件名 ID 保持不变)
- 置顶:`~/Documents/闪记/.pins.json`(保存 `noteId`，不再在应用内重命名时改成文件名)
- 临时覆盖目录?启动前设置环境变量 `SHANJI_DIR=/path/to/dir`

## 功能(对应竞品调研的 MVP 清单)

- 打开即写,350ms 自动保存,零配置
- ⌘F 搜索(标题 + 正文),回车直达匹配笔记并高亮;⌘K 快速跳转,或输入新标题回车直接新建
- `#标签` 扁平归类:正文即时解析,侧栏过滤,编辑器顶部显示当前笔记标签;正文里的标签高亮显示,⌘点击即按它筛选
- 置顶笔记:右键置顶/取消,侧栏「置顶」分区在前(全部 Top5 都有,`.pins.json` 纯文本存储)
- 随机回顾(flomo 式):⌘⌥R 随机跳到一条旧笔记,唤醒写过就忘的内容
- 菜单栏速记:菜单栏 ✏️ 或全局热键 ⌥Space 呼出/隐藏主窗口,呼出即聚焦编辑区;关窗后应用驻留菜单栏
- 小改动每 5 分钟留一份快照，大改动即时留一份。恢复前先存档当前磁盘版本和未保存草稿。
- 历史版本双栏预览:左边选快照,右边看全文和与当前版本的字数差,可复制内容或恢复
- 打开笔记时重新读盘。检测到本地草稿与外部修改冲突时暂停保存，可将草稿另存为新笔记或导出 TXT。
- 同步外部改动:监听笔记目录,别的工具新建、删除、改名笔记,或者用「写临时文件再替换」的方式保存,都会自动出现在侧栏;切回本应用时也会同步一次。外部工具原地覆盖写文件内容(重定向、追加)不会触发目录监听,所以应用在前台时还会每 3 秒在后台比对一次各篇的修改时间和大小,有出入才同步,没改动时主线程不读盘;切到后台后停止比对,回来时再同步一次。读写走系统文件协调
- 笔记目录读不出来(权限被收回、磁盘没挂载):侧栏和编辑区顶部说明原因并提供「重新读取」,不会显示成「笔记全没了」;目录读不了的时候列表保持原样
- 删除笔记前会再确认一次，正文和历史快照移到废纸篓，可在 Finder 找回。
- 导出菜单支持 TXT 副本、在 Finder 中显示文件和 ZIP 备份。备份包含历史、附件和置顶信息，跳过符号链接、同名旧备份和使用默认命名的旧备份。
- 编辑区直接渲染 Markdown:首行即标题,`##` 小标题、**加粗**、`代码`、链接、引用、分隔线、代码块即写即显,
  `- [ ]` 是可点的勾选框。文件始终是纯 Markdown,渲染只是显示层;列表前缀、代码围栏这类标记平时收起,光标进去才显示原文。
  行内标记(加粗、代码、链接的括号和地址)同样平时收起,光标进入该处才显形
- 已勾选的待办项淡化并加删除线;⇧⌘L 让当前行在「普通 / 未勾选 / 已勾选」间切换
- 本地图片:独立成行的 `![](...)` 直接显示;粘贴截图自动存到 `.assets/` 并插入相对路径,⌘点击图片用系统默认应用打开
- ⌘点击链接:网页和邮件地址交给系统打开;指向笔记目录里附件的相对路径(如 `[手册](.assets/手册.pdf)`)用默认应用打开;其余的不打开——`file:` 地址、自定义协议、本地路径,笔记内容不能借一次点击启动任意程序
- `#标签` 的统计和编辑器里的高亮是同一套规则:行内代码、链接、围栏代码块里的井号词都不算标签
- 列表和引用里回车自动续行;⌘B / ⌘I / ⇧⌘X / ⌘E 开关加粗、斜体、删除线、行内代码
- 专注模式 `⌘\` 收起侧栏;⌥⌘↑ / ⌥⌘↓ 在笔记间切换
- 外观与设置(⌘,):四套一眼可分的主题,整套铺满窗口(纸面、侧栏、搜索框、标签胶囊、强调色一起换):
  暖纸(米色纸面 + 沙色侧栏 + 琥珀)、纯净(纯白 + 冷灰 + 蓝)、青竹(青瓷 + 苔绿 + 玉绿)、黑白(白 + 灰 + 一点红);
  四种字体,字号与行距可调,实时预览;还能更改笔记目录、设置登录时自动启动(需先把应用放进「应用程序」)
- 保存状态不打扰:「保存中 / 已保存」只在顶栏停留两秒多。保存出错常驻提醒,带「重试」「另存草稿」,存上之前不能关;其它出错提醒(删除、新建、备份、导出失败等)可以关掉,要再做一遍就用原处的命令
- 侧栏摘要自动去掉 Markdown 标记(清单显示为 ☐ / ☑,图片显示为 [图片]),标题末尾的标签不重复显示
- 深浅色跟随系统
- 新建笔记首次输入标题后,文件自动按标题命名

## 快捷键

| 按键 | 作用 |
|---|---|
| ⌥Space | 全局呼出/隐藏闪记(被输入法占用时自动退化为 ⌃⌥Space) |
| ⌘N | 新建笔记(已有空笔记会复用,不堆积) |
| ⌘K | 快速跳转笔记(或输入新标题回车新建) |
| ⌘F | 聚焦搜索框(回车直达匹配笔记并高亮) |
| ⌘G | 页内查找下一个匹配项 |
| ⌘\ | 专注模式(收起/展开侧栏) |
| ⌥⌘↑ / ⌥⌘↓ | 切换上一条 / 下一条笔记 |
| ⌘⌥R | 随机回顾 |
| ⌘S | 立即保存 |
| ⌘B / ⌘I | 加粗 / 斜体 |
| ⇧⌘X / ⌘E | 删除线 / 行内代码 |
| ⇧⌘L | 切换当前行待办勾选框 |
| ⌘, | 外观与设置 |
| ⌘点击 | 标签:按它筛选;图片:用系统默认应用打开;链接:打开链接 |
| Esc | 在搜索框内清除搜索;在快速跳转里关闭 |

## 设计取舍(为什么没有 XX)

- 不做文件夹层级 → 标签 + 搜索足够(Keep / Simplenote / Bear / flomo 的一致选择)
- 不做富文本工具栏 → 文件始终是纯 Markdown(任何编辑器都能打开),编辑区只是把 Markdown 渲染出来
- 不做协作 / 数据库 / AI → 第一阶段明确不做(见 `docs/竞品调研-行业Top5.md` 第六节)

## HarmonyOS HAP（与 macOS 共用 main）

- 鸿蒙实现位于 `harmony/`，与 macOS Swift 源码共用同一 Git 仓库和版本来源，不单独发布 Release。
- 本地测试：`npm run test:harmony`；构建：`npm run build:harmony`；本机测试签名：`npm run sign:harmony`。
- 产物：`harmony/dist/Shanji-<版本>-unsigned.hap` 与 `Shanji-<版本>-debug-signed.hap`。
- 当前为本地记事 MVP：只创建/加载/导入 `.txt`（正文支持 Markdown 预览），支持新建/编辑/自动保存、搜索、置顶、删除、主题与字号设置。历史快照、随机回顾和菜单栏速记等 macOS 高级能力尚未移植。
- 可选的服务器同步已实现（`www/sync.mjs` + 原生 HTTP 桥，见 [`docs/sync.md`](docs/sync.md)）；ArkTS 可在本机编译，真机验证待完成。
- 详见 `harmony/README.md`。

## 发版

### 日常提交与 CI

- 推送 `main` 或提交 PR 时，`.github/workflows/ci.yml` 在 macOS runner 上运行：
  - `npm ci --ignore-scripts`：安装数据格式校验依赖；
  - `./test.sh`：数据层逻辑测试 + 编辑器行为测试 + 整个应用类型检查；
  - `npm run test:harmony`：HarmonyOS 核心逻辑、跨平台数据格式、同步计划与鸿蒙页面层端到端（Node 24）；
  - `npm test --prefix sync-server`：同步服务端；
  - `./build.sh`：构建 `build/闪记.app`。
- CI 只验证，不会上传构建产物，也不会自动创建 Release。

### 本地一键发布

发布由仓库根的 `release.sh` 完成，需要 macOS 和已登录的 GitHub CLI（`gh`），且发布前工作区必须干净：

```bash
./release.sh vX.Y.Z
```

脚本按以下顺序执行：

1. **前置检查**
   - 检查 `gh` 可用、工作区无未提交改动；
   - 拉取最新 tag；
   - 检查本地和远端是否已存在同名 tag；若存在但指向别的提交，立即拒绝发布；
   - 版本号有三处：`Info.plist` 是 macOS 的；`package.json` 是鸿蒙侧的唯一来源（构建 HAP 时
     `harmony/scripts/sync-version.mjs` 从它同步 `versionName` / `versionCode`）；`package-lock.json` 的根
     `version` 和 `packages[""].version` 记录同一个版本号（npm 不会自己跟着 `package.json` 改）。任何一处不是 `X.Y.Z`，
     脚本就把它们一起改掉，并同步 HAP 的版本元数据（`app.json5`、`oh-package.json5`、`NativeBridge.ets`），
     自动提交一次 `build: 源码版本号同步为 X.Y.Z`，tag 打在这个提交上。`package-lock.json` 若不是 npm 的标准排版，
     脚本会拒绝而不是整份重排。
2. **1/5 测试**：执行 `./test.sh`。
3. **2/5 构建与重签名**：执行 `./build.sh` 生成 `build/闪记.app`，核对产物版本；把构建号（当前提交数）只写入打包产物的 `CFBundleVersion`，源码中的 `CFBundleVersion` 保持 `1`，随后按固定 designated requirement 重签名并执行 `codesign --verify --deep --strict`。
4. **3/5 打包 ZIP**：生成 `build/Shanji-vX.Y.Z-macOS.zip`，内含 `闪记.app`。
5. **4/5 打标签并推送**：创建 `vX.Y.Z` 标签并推送当前提交与标签。
6. **5/5 GitHub Release**：
   - 默认按上一个版本标签以来的提交生成更新说明，排除版本号同步提交，末尾附 `compare` 对比链接；
   - 也可以自定义说明：
     ```bash
     RELEASE_NOTES=说明.md ./release.sh vX.Y.Z
     ```
   - Release 不存在时执行 `gh release create vX.Y.Z`，标题为 `闪记 vX.Y.Z`，上传 ZIP 并标记 latest；
   - Release 已存在但缺少 ZIP 时补传附件并更新说明；
   - Release 已存在且已有同名 ZIP 时不再覆盖附件，也不覆盖网页上手动修改过的说明。

### 失败重跑与产物

- 中途失败（断网、`gh` 报错等）可直接重跑同一条 `./release.sh vX.Y.Z`：测试、构建和打包会重新执行，已完成的版本号提交、标签创建和推送会跳过，缺失的 Release 附件会补传。
- 发布产物：`build/Shanji-vX.Y.Z-macOS.zip`。
- 发布使用 ad-hoc 签名，未做 Apple 公证；首次打开若被 Gatekeeper 拦截，按上方安装说明右键 → 打开。
- HarmonyOS HAP 不包含在 macOS Release 中；HAP 使用根目录的 `npm run test:harmony`、`npm run build:harmony`、`npm run sign:harmony` 单独构建和测试签名，签名产物不随本仓库 Release 自动发布。
- **旧版本保留策略**：`.github/workflows/prune-releases.yml` 会在新 Release 发布后、每周定时以及手动触发时，按发布时间只保留最近 5 个正式 Release（草稿不计入），更早的 Release 及其标签会被自动删除。

## 图标(双状态)

- **运行中程序坞**:`DockIcon-512.png`(暗金版)——AppDelegate 启动时 `NSApp.applicationIconImage` 运行时设置(旧式 icns 会被 macOS 26+ 套玻璃底板,运行时 PNG 不受影响)
- **退出/访达**:`AppIcon3.icns`(亮色版,旧式块集)
- 再生成:`packaging/generate-icons.sh` 一键完成。源图 `packaging/icon-source.png`(运行态)/ `icon-quit-source.png`(退出态)
  是 1254² 的方图 → 圆角 + 缩进 1024 画布(主体占 92%、圆角半径 210,四周留一圈呼吸边)→ 程序坞 PNG 用 `sips`,
  退出态用 `make-icns` 组装旧式块集。换源图只需替换这两张 PNG 再跑脚本。
- 改图后若程序坞里退出态的砖块不刷新,删除 `/var/folders/<user>/C/com.apple.dock.iconcache` 再 `killall Dock`。

## 开发与验证

```bash
./test.sh                                   # 逻辑测试 + 编辑器行为测试(离屏窗口里模拟按键/点击) + 整个应用的类型检查
SHANJI_DIR=/tmp/预览目录 SHANJI_SNAPSHOT=/tmp/shot.png \
  build/闪记.app/Contents/MacOS/Shanji      # 让应用把自己的窗口截成图后退出,不需要屏幕录制授权
```

截图入口平时不触发,专供改界面后自查:带 `SHANJI_SNAPSHOT_DARK=1` 截深色,`-shanji.appearance.theme clean`
指定主题,`SHANJI_SNAPSHOT_SHEET=1 SHANJI_SNAPSHOT_INLINE_SHEET=1` 截「外观与设置」面板,
`SHANJI_SNAPSHOT_STATUS="保存失败：…"` 看出错横幅,`SHANJI_SNAPSHOT_HOVER=更多` 看顶栏按钮的悬停态,
`SHANJI_SNAPSHOT_CARET=位置` 看光标进到标记里的样子,`SHANJI_SNAPSHOT_SCROLL=bottom` 滚到底部。
本机没有「屏幕录制 / 辅助功能」授权时,从外部 `screencapture` 截到的是黑的,也替用户点不了——这是唯一可靠的目检手段。
