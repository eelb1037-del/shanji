<p align="center"><img src="packaging/icon-1024.png" width="128" alt="闪记图标"></p>

# 闪记 Shanji — 极简本地记事本(macOS 原生)

[![CI](https://github.com/eelb1037-del/shanji/actions/workflows/ci.yml/badge.svg)](https://github.com/eelb1037-del/shanji/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/eelb1037-del/shanji?label=%E6%9C%80%E6%96%B0%E7%89%88)](https://github.com/eelb1037-del/shanji/releases)

「最快从打开到输入」的中文记事本。无账号、无数据库、不联网:
**每条笔记就是你文件夹里的一个 .md 文件**,数据完全属于你。

> CI:推送到 main 会自动跑逻辑测试并构建 .app(见 `.github/workflows/ci.yml`)。
> 下载最新构建:见 [Releases](https://github.com/eelb1037-del/shanji/releases)。

## 安装(Release 下载)

1. 下载 `Shanji-vX.Y.Z-macOS.zip` 解压,拖入「应用程序」
2. 首次打开若提示无法验证开发者:右键 → 打开
3. 允许访问「文稿」文件夹(笔记存在 `~/Documents/闪记/`)

## 运行

```bash
./build.sh          # 编译到 build/闪记.app
open build/闪记.app
```

首次启动 macOS 会询问访问「文稿」文件夹的权限,点允许即可。

## 数据在哪

- 笔记:`~/Documents/闪记/*.md`(纯 Markdown 文件,任何编辑器都能打开)
- 版本快照:`~/Documents/闪记/.history/<笔记名>/`(每条最多 20 份)
- 想换位置?启动前设置环境变量 `SHANJI_DIR=/path/to/dir`

## 功能(对应竞品调研的 MVP 清单)

- 打开即写,350ms 自动保存,零配置
- ⌘F 全文搜索(标题 + 正文)
- `#标签` 扁平归类:正文即时解析,侧栏过滤,编辑器顶部显示当前笔记标签
- 置顶笔记:右键置顶/取消,侧栏「置顶」分区在前(全部 Top5 都有,`.pins.json` 纯文本存储)
- 随机回顾(flomo 式):✨ 一键跳到旧笔记,唤醒写过就忘的内容
- 菜单栏速记:菜单栏 ✏️ 或全局热键 ⌥Space 呼出/隐藏主窗口,呼出即聚焦编辑区;关窗后应用驻留菜单栏
- 小改动每 5 分钟留一份快照，大改动即时留一份。恢复前先存档当前磁盘版本和未保存草稿。
- 打开笔记时重新读盘。检测到本地草稿与外部修改冲突时暂停保存，可将草稿另存为新笔记或导出 TXT。
- 删除笔记时，正文和历史快照移到废纸篓，可在 Finder 找回。
- 导出菜单支持 TXT 副本、在 Finder 中显示文件和 ZIP 备份。备份包含历史、附件和置顶信息，跳过符号链接、同名旧备份和使用默认命名的旧备份。
- 深浅色跟随系统
- 新建笔记首次输入标题后,文件自动按标题命名

## 快捷键

| 按键 | 作用 |
|---|---|
| ⌥Space | 全局呼出/隐藏闪记(被输入法占用时自动退化为 ⌃⌥Space) |
| ⌘N | 新建笔记(已有空笔记会复用,不堆积) |
| ⌘F | 聚焦搜索框 |
| ⌘⌥R | 随机回顾 |
| ⌘S | 立即保存 |
| Esc | 在搜索框内清除搜索 |

## 设计取舍(为什么没有 XX)

- 不做文件夹层级 → 标签 + 搜索足够(Keep / Simplenote / Bear / flomo 的一致选择)
- 不做富文本工具栏 → 纯文本 + Markdown 快捷输入
- 不做协作 / 数据库 / AI → 第一阶段明确不做(见 `docs/竞品调研-行业Top5.md` 第六节)

## 发版

```bash
./release.sh vX.Y.Z   # 测试 → 构建 → zip → tag → push → GitHub Release(挂 .app)
```

说明:`--generate-notes` 自动按提交生成更新说明;zip 命名 `Shanji-vX.Y.Z-macOS.zip`。

## 图标(双状态)

- **运行中程序坞**:`DockIcon-512.png`(暗金版)——AppDelegate 启动时 `NSApp.applicationIconImage` 运行时设置(旧式 icns 会被 macOS 26+ 套玻璃底板,运行时 PNG 不受影响)
- **退出/访达**:`AppIcon3.icns`(亮色版,旧式块集)
- 再生成:源图 `packaging/icon-source.png`(运行态)/ `icon-quit-source.png`(退出态)→ 圆角蒙版 22.4% + 缩放 1024 → `make-icns` 组装旧式块集 + `sips` 出 512。改图后若 Dock 砖块不刷新,删除 `/var/folders/<user>/C/com.apple.dock.iconcache` 再 `killall Dock`。
