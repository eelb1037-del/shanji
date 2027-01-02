# 闪记 HarmonyOS HAP

`harmony/` 是闪记的鸿蒙本地实现，与 macOS Swift 源码共存在同一个 Git 仓库的 `main`，不单独发布 Release。

## 当前能力

- 新建、编辑、删除 Markdown 笔记，350ms 自动保存；
- 每篇笔记独立保存为应用沙箱 `shanji-data/notes/*.txt`；只自动加载、新建和导入 `.txt`，不会把目录下 `.md` 自动带入；
- 支持 Shanji Vault v0/v1 双读与按需迁移：`.shanji.json` 分离稳定 `noteId` 和正文 `file`，旧文件名 stem 可继续作为 legacy ID；
- 标题/正文搜索、按 `noteId` 置顶、修改时间排序；旧 `localStorage` 绝对路径置顶会安全转换，`.pins.json` 原子写失败不会显示成功；
- 编辑/预览切换，支持标题、粗体、行内代码、链接、列表、待办、引用、代码块和本地图片；
- 暖纸、纯净、青竹、黑白四套主题，字号和行距设置；
- 通过系统文件选择器导入 `.txt`，支持纯文本文件关联打开；导入/关联正文会复制进正式笔记库并分配 ID，不直接编辑 `imports/` 临时文件；
- 快捷键：Ctrl/Cmd+N 新建、Ctrl/Cmd+S 保存、Ctrl/Cmd+F 搜索、Ctrl/Cmd+B/I/E 加粗/斜体/行内代码、Shift+Ctrl/Cmd+L 待办切换。

当前版本是本地记事 MVP，不包含 macOS 版的历史快照、随机回顾、菜单栏速记和原生编辑器标记自动收起等高级能力。可选的服务器同步已实现（见 [`../docs/sync.md`](../docs/sync.md)），默认关闭。

## 构建与测试

从仓库根目录执行：

```sh
npm run test:harmony     # 核心纯逻辑 + 同步页面层端到端（需要 Node 24）
npm run build:harmony    # 同步版本号并构建未签名 HAP
npm run sign:harmony     # 使用本机 UDID 和 SDK 测试证书签名
hdc install -r harmony/dist/Shanji-0.3.5-debug-signed.hap
```

`build.sh` 面向装了命令行 SDK 的机器。只装了 DevEco Studio 的 Mac 也能编译 ArkTS（不用等真机就能发现 `.ets` 的编译错误）：

```sh
cd harmony && D=/Applications/DevEco-Studio.app/Contents && \
JAVA_HOME="$D/jbr/Contents/Home" DEVECO_SDK_HOME="$D/sdk" OHOS_SDK="$D/sdk/default/openharmony" \
PATH="$D/tools/hvigor/bin:$D/tools/node/bin:$JAVA_HOME/bin:$OHOS_SDK/toolchains/lib:$PATH" \
hvigorw assembleHap --mode module -p product=default -p buildMode=debug --no-daemon
```

版本号唯一来源是根目录 `package.json`；`scripts/sync-version.mjs` 会同步到 HAP 的 `AppScope/app.json5`、`oh-package.json5` 和 `NativeBridge.ets`。

## 结构

- `entry/src/main/ets/`：UIAbility、ArkWeb 页面与原生文件桥接；
- `entry/src/main/resources/rawfile/www/`：自包含的 HTML/CSS/ES Module 笔记前端；`vault.mjs` 是无 DOM/原生依赖的 v0/v1 共享迁移纯逻辑；
- `entry/src/main/resources/rawfile/sample.md`：首次启动的欢迎笔记；
- `tests/`：不依赖 DOM 的标题、搜索、排序、Markdown 安全渲染、Vault golden fixtures 与同步计划测试；`static.test.mjs` 校验页面与原生桥的接线（代理名单、元素 id、回调）；`sync-page.test.mjs` 用假 DOM + 内存版原生桥把 `app.mjs` 整份跑起来，HTTP 打到进程内的真实服务端。macOS CI 和 HAP 设备验证边界见 `../docs/data-format.md` 第 12 节；
- `scripts/`：构建、版本同步与本机测试签名。

## 数据与安全

- 笔记仅保存在应用沙箱，不需要账号或第三方服务；默认不联网，只有在设置里开启服务器同步后才通过原生桥发请求（页面本身仍禁止直接连接）；
- 开启同步后，Token 存在原生 `preferences`（应用沙箱内的明文，SDK 没有可用的加密级别），服务器地址和开关存在 `localStorage`，同步状态存在笔记目录的 `.shanji-sync.json`；原生桥只允许 `https://`，或私网地址的 `http://`；
- 原生桥接限制文件访问在应用沙箱内，正文、清单和置顶经 `writeText` 使用同目录唯一临时文件、完整写入、`fsyncSync` 与 `renameSync` 原子替换，失败时保留旧文件；系统选择器送入 `imports/` 的临时副本完成后再经该接口写正式正文；
- 页面禁止远程脚本和远程连接，Markdown 内嵌 HTML 默认转义，`javascript:` 等危险链接不会执行；
- 本地图片通过 `/api/local/` 受控读取；外部 http/https/mailto 链接交给系统打开。
