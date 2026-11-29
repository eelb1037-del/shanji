// 闪记 — 逻辑测试(数据层,不依赖 UI)

import Foundation

@main
struct RunTests {
    static func main() {
        var passed = 0
        func check(_ cond: Bool, _ name: String) {
            precondition(cond, "❌ \(name)")
            passed += 1
            print("  ✓ \(name)")
        }

        print("运行闪记逻辑测试…")

        // 1) 纯文本工具
        check(extractTags(from: "记录 #工作 与 #生活,再来一个 #工作,以及 #todo-2") == ["工作", "生活", "todo-2"],
              "标签解析:中文/英文/去重")
        check(extractTags(from: "C# 不是标签,井号后是空格也不算") == [],
              "标签解析:误判排除")
        check(firstNonEmptyLine("\n\n  会议纪要  \n正文") == "会议纪要",
              "标题取首行非空")
        check(previewLine("标题\n\n  正文第一段 ") == "正文第一段",
              "预览取第二段")
        check(slug("会议/纪要: 下周?").contains("会议") && !slug("a/b").contains("/"),
              "文件名安全化")

        // 2) 新建与保存
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("shanji-test-\(UUID().uuidString)", isDirectory: true)
        let store = NoteStore(directory: dir)
        check(store.notes.count == 1 && firstNonEmptyLine(store.draft) == "欢迎使用闪记",
              "首启种子笔记")
        store.createNote()
        check(store.notes.count == 2 && store.draft.isEmpty,
              "新建笔记")
        store.draft = "会议纪要 #工作\n下周三评审"
        store.saveNow(id: store.selectedId!)
        let mdFiles = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "md" }
        check(mdFiles.count == 2, "草稿已落盘")

        // 3) 重启加载 + 按标题命名
        let store2 = NoteStore(directory: dir)
        check(store2.notes.count == 2, "重启后加载")
        check(store2.notes.contains { $0.title == "会议纪要 #工作" && $0.tags == ["工作"] },
              "标题与标签恢复")
        check(store2.notes.contains { $0.id.hasPrefix("会议纪要") },
              "文件自动按标题命名")

        // 4) 搜索与标签过滤
        store2.query = "评审"
        check(store2.visibleNotes.count == 1, "全文搜索命中正文")
        store2.query = ""
        store2.tagFilter = "工作"
        check(store2.visibleNotes.count == 1, "标签过滤")
        store2.tagFilter = nil

        // 5) 大改动 → 版本快照
        store2.select(store2.notes.first { $0.title == "会议纪要 #工作" }!.id)
        store2.draft = String(repeating: "全新内容,", count: 150)
        store2.saveNow(id: store2.selectedId!)
        let history = store2.historyEntries(id: store2.selectedId!)
        check(history.count == 1 && history[0].content == "会议纪要 #工作\n下周三评审",
              "版本快照")

        // 6) 删除(移到废纸篓)
        let before = store2.notes.count
        store2.deleteSelected()
        check(store2.notes.count == before - 1 && store2.selectedId != nil,
              "删除后自动选中")

        // 7) 置顶:切换 / 排序 / 持久化(置顶 id 跟随文件改名)
        store2.createNote()
        store2.draft = "待办事项 #todo\n买牛奶"
        store2.saveNow(id: store2.selectedId!)
        let todoId = store2.notes[0].id                       // 最新修改的
        let welcomeId = store2.notes[1].id                    // 旧的
        store2.togglePin(welcomeId)
        check(store2.isPinned(welcomeId) && store2.notes[0].id == welcomeId,
              "置顶排序:置顶条目越到最前")
        let store3 = NoteStore(directory: dir)
        check(store3.isPinned(welcomeId), "置顶持久化(重启恢复)")
        store3.togglePin(welcomeId)
        check(!store3.isPinned(welcomeId), "取消置顶")

        // 8) flomo 式随机回顾:跳到另一条
        let cur = store3.selectedId!
        let picked = store3.reviewRandom()
        check(picked != nil && picked != cur, "随机回顾跳到另一条")

        // 9) 全部备份:zip 生成且非空
        let zipURL = dir.appendingPathComponent("backup-test.zip")
        let zipped = store3.exportBackup(to: zipURL)
        let size = (try? FileManager.default.attributesOfItem(atPath: zipURL.path))
            .flatMap { $0[.size] as? Int } ?? 0
        check(zipped && size > 0, "全部备份 ZIP 生成")

        print("✅ 全部 \(passed) 项测试通过")
    }
}
