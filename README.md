<p align="center"><img src="packaging/icon-1024.png" width="128" alt="闪记图标"></p>

# 闪记 Shanji — 极简本地记事本(macOS 原生)

[![CI](https://github.com/eelb1037-del/shanji/actions/workflows/ci.yml/badge.svg)](https://github.com/eelb1037-del/shanji/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/eelb1037-del/shanji?label=%E6%9C%80%E6%96%B0%E7%89%88)](https://github.com/eelb1037-del/shanji/releases)

「最快从打开到输入」的中文记事本。无账号、无数据库、不联网:
**每条笔记就是你文件夹里的一个 .md 文件**,数据完全属于你。

> CI:推送到 main 会自动跑测试并构建 .app 做验证,不保存构建产物(见 `.github/workflows/ci.yml`)。
> 下载安装包:见 [Releases](https://github.com/eelb1037-del/shanji/releases)。

## 安装(Release 下载)

1. 下载 `Shanji-vX.Y.Z-macOS.zip` 解压,拖入「应用程序」
2. 首次打开若提示无法验证开发者:右键 → 打开
3. 允许访问「文稿」文件夹(笔记默认存在 `~/Documents/闪记/`)

## 运行

```bash
./build.sh          # 编译到 build/闪记.app
open build/闪记.app
```

首次启动 macOS 会询问访问「文稿」文件夹的权限,点允许即可。

## 数据在哪

- 笔记:`~/Documents/闪记/*.md`(纯 Markdown 文件,任何编辑器都能打开;可在「外观与设置」里改到 iCloud Drive 目录实现多机同步)
- 图片附件:`~/Documents/闪记/.assets/`(粘贴截图自动落盘并插入相对路径 Markdown)
- 版本快照:`~/Documents/闪记/.history/<笔记名>/`(每条最多 20 份)
- 置顶:`~/Documents/闪记/.pins.json`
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
- 实时同步外部改动:监听笔记目录,iCloud 或其他编辑器的增删改会自动出现在侧栏;读写走系统文件协调
- 删除笔记前会再确认一次，正文和历史快照移到废纸篓，可在 Finder 找回。
- 导出菜单支持 TXT 副本、在 Finder 中显示文件和 ZIP 备份。备份包含历史、附件和置顶信息，跳过符号链接、同名旧备份和使用默认命名的旧备份。
- 编辑区直接渲染 Markdown:首行即标题,`##` 小标题、**加粗**、`代码`、链接、引用、分隔线、代码块即写即显,
  `- [ ]` 是可点的勾选框。文件始终是纯 Markdown,渲染只是显示层;列表前缀、代码围栏这类标记平时收起,光标进去才显示原文。
  行内标记(加粗、代码、链接的括号和地址)同样平时收起,光标进入该处才显形
- 已勾选的待办项淡化并加删除线;⇧⌘L 让当前行在「普通 / 未勾选 / 已勾选」间切换
- 本地图片:独立成行的 `![](...)` 直接显示;粘贴截图自动存到 `.assets/` 并插入相对路径,⌘点击图片用系统默认应用打开
- 列表和引用里回车自动续行;⌘B / ⌘I / ⇧⌘X / ⌘E 开关加粗、斜体、删除线、行内代码
- 专注模式 `⌘\` 收起侧栏;⌥⌘↑ / ⌥⌘↓ 在笔记间切换
- 外观与设置(⌘,):四套一眼可分的主题,整套铺满窗口(纸面、侧栏、搜索框、标签胶囊、强调色一起换):
  暖纸(米色纸面 + 沙色侧栏 + 琥珀)、纯净(纯白 + 冷灰 + 蓝)、青竹(青瓷 + 苔绿 + 玉绿)、黑白(白 + 灰 + 一点红);
  四种字体,字号与行距可调,实时预览;还能更改笔记目录、设置登录时自动启动(需先把应用放进「应用程序」)
- 保存状态不打扰:「保存中 / 已保存」只在顶栏停留两秒多,出错才常驻提醒(带「重试」「另存草稿」)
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

## 发版

```bash
./release.sh vX.Y.Z   # 测试 → 构建 → zip → tag → push → GitHub Release(挂 .app)
```

说明:GitHub 自动生成的更新说明(`--generate-notes`)只列 PR,不列普通提交,发版后要到 Releases 里手动补一段功能摘要;
zip 命名 `Shanji-vX.Y.Z-macOS.zip`;版本号和构建号只写进打包产物,源码 `Info.plist` 的版本号记得在发版时一并改掉。

## 图标(双状态)

- **运行中程序坞**:`DockIcon-512.png`(暗金版)——AppDelegate 启动时 `NSApp.applicationIconImage` 运行时设置(旧式 icns 会被 macOS 26+ 套玻璃底板,运行时 PNG 不受影响)
- **退出/访达**:`AppIcon3.icns`(亮色版,旧式块集)
- 再生成:`packaging/generate-icons.sh` 一键完成。源图 `packaging/icon-source.png`(运行态)/ `icon-quit-source.png`(退出态)
  是 1254² 的方图 → 圆角 + 缩进 1024 画布(主体占 92%、圆角半径 210,四周留一圈呼吸边)→ 程序坞 PNG 用 `sips`,
  退出态用 `make-icns` 组装旧式块集。换源图只需替换这两张 PNG 再跑脚本。
- 改图后若程序坞里退出态的砖块不刷新,删除 `/var/folders/<user>/C/com.apple.dock.iconcache` 再 `killall Dock`。

## 开发与验证

```bash
./test.sh                                   # 逻辑测试 + 编辑器行为测试(离屏窗口里模拟按键/点击)
SHANJI_DIR=/tmp/预览目录 SHANJI_SNAPSHOT=/tmp/shot.png \
  build/闪记.app/Contents/MacOS/Shanji      # 让应用把自己的窗口截成图后退出,不需要屏幕录制授权
```

截图入口平时不触发,专供改界面后自查:带 `SHANJI_SNAPSHOT_DARK=1` 截深色,`-shanji.appearance.theme clean`
指定主题,`SHANJI_SNAPSHOT_SHEET=1 SHANJI_SNAPSHOT_INLINE_SHEET=1` 截「外观与设置」面板,
`SHANJI_SNAPSHOT_STATUS="保存失败：…"` 看出错横幅,`SHANJI_SNAPSHOT_HOVER=更多` 看顶栏按钮的悬停态,
`SHANJI_SNAPSHOT_CARET=位置` 看光标进到标记里的样子,`SHANJI_SNAPSHOT_SCROLL=bottom` 滚到底部。
本机没有「屏幕录制 / 辅助功能」授权时,从外部 `screencapture` 截到的是黑的,也替用户点不了——这是唯一可靠的目检手段。
