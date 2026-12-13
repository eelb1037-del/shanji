# 性能基准

改动性能相关的代码前后，用同一个基准各跑一遍再对比。基准直接编译 `NoteStore` / `EditorStyle` /
`NoteEditor` 三个源文件（优化参数与应用的 `build.sh` 一致），在离屏窗口里操作真实的编辑器，
不读写 `~/Library` 里的任何东西（`UserDefaults` 和数据目录都换成内存的）。

```bash
bash bench/build.sh          # 编译出 bench/bench（已忽略，不进仓库）
./bench/bench type           # 编辑器：打开、打字、回车、移动光标、长段落
./bench/bench store          # 数据层：启动、搜索、切笔记、同步、保存
```

对比改动前后（各编一份、交替跑 3 轮、取中位）：

```bash
git worktree add ../shanji-before <改动前的提交>
bash bench/ab.sh ../shanji-before 3
```

其余模式见 `bench.swift` 头部的注释。`longtype` / `longmid` / `search` / `open` 是循环跑同一件事的，
配合系统的 `sample` 抓热点用：`./bench/bench longmid 3000 & sleep 2; sample $(pgrep -x bench) 5`。

## 读数时注意

- 都是「每键 / 每次」的耗时，取中位数；P95 和最大值另列，偶发的最大值（首次排版、系统抖动）不代表日常。
- 打字的「插入」是 `insertText` 同步返回前的时间（含上样式），「延后」是排在主队列里下一轮才做的
  显隐更新，「绘制」是把可见区域画一遍。三者相加约等于用户从按键到看见字符的延迟。
- 不同机器、不同系统版本上的绝对数字不能直接比；只在同一台机器上做前后对比。
- **不到 1 毫秒的项目，前后差零点几毫秒不要当真。** CPU 的频率跟着负载走：改动后一项前面的活变轻了，
  轮到它时 CPU 可能还没升频，量出来反而更慢（「标签过滤」就这样被看慢过）。要看这个量级，把那一项
  单独重复上百次取中位。
- 样本笔记由 `bench.swift` 里的段落循环拼成，带行内标记、清单和链接；行数在每段的标题里。
