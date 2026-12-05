// 闪记 — 逻辑测试(数据层,不依赖 UI)
// 卫生:UserDefaults/废纸篓全部注入,不碰真实环境;失败累计汇报,不因单条中断

import Foundation
import AppKit

@main
struct RunTests {
    @MainActor
    static func main() {
        var passed = 0
        var failures: [String] = []
        func log(_ message: String) {
            FileHandle.standardOutput.write(Data((message + "\n").utf8))
        }
        func check(_ cond: Bool, _ name: String) {
            if cond {
                passed += 1
                log("  ✓ \(name)")
            } else {
                failures.append(name)
                log("  ❌ \(name)")
            }
        }
        func require<T>(_ value: T?, _ description: String) -> T {
            guard let value else {
                log("  ❌ 后续测试缺少 \(description)")
                exit(1)
            }
            return value
        }

        log("运行闪记逻辑测试…")
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("shanji-test-\(UUID().uuidString)", isDirectory: true)
        let suite = "shanji-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            try? fm.removeItem(at: dir)
            defaults.removePersistentDomain(forName: suite)
        }

        // 1) 纯文本工具
        check(extractTags(from: "记录 #工作 与 #生活,再来一个 #工作,以及 #todo-2") == ["工作", "生活", "todo-2"],
              "标签解析:中文/英文/去重")
        check(extractTags(from: "C# 不是标签,井号后是空格也不算,https://a.com#section 也不是") == [],
              "标签解析:误判排除(C#、空格、URL 锚点)")
        check(extractTags(from: "颜色 #ffffff 不算标签,但 #真标签 算") == ["真标签"],
              "标签解析:十六进制色值排除")
        check(extractTags(from: "```\n#代码块里的标签\n```\n正文 #真标签") == ["真标签"],
              "标签解析:跳过围栏代码块")
        check(firstNonEmptyLine("\n\n  会议纪要  \n正文") == "会议纪要",
              "标题取首行非空")
        check(firstNonEmptyLine("abc\r\ndef") == "abc",
              "CRLF 归一:标题不拿整篇")
        check(previewLine("标题\n\n  正文第一段 ") == "正文第一段",
              "预览取第二段")
        check(slug("会议/纪要: 下周?").contains("会议") && !slug("a/b").contains("/"),
              "文件名安全化")
        check(slug(".config 备忘") == "config 备忘" && !slug(".x").hasPrefix("."),
              "文件名安全化:去前导点")
        check(slug("..") == "未命名", "文件名安全化:纯点回退")

        // 2) 新建与保存
        let store = NoteStore(directory: dir, defaults: defaults)
        store.showsSaveFailureAlert = false
        check(store.notes.count == 1 && firstNonEmptyLine(store.draft) == "欢迎使用闪记",
              "首启种子笔记")
        store.createNote()
        check(store.notes.count == 2 && store.draft.isEmpty,
              "新建笔记")
        store.draft = "会议纪要 #工作\n下周三评审"
        store.saveNow(id: store.selectedId!)
        let mdFiles = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "md" }
        check(mdFiles.count == 2, "草稿已落盘")

        // 3) 重启加载 + 按标题命名
        let store2 = NoteStore(directory: dir, defaults: defaults)
        store2.showsSaveFailureAlert = false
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

        // 6) 删除(注入式删除,不碰真实废纸篓)
        store2.trashHandler = { url in try fm.removeItem(at: url) }
        let before = store2.notes.count
        store2.deleteSelected()
        check(store2.notes.count == before - 1 && store2.selectedId != nil,
              "删除后自动选中")

        // 7) 置顶:切换 / 排序 / 持久化(置顶 id 跟随文件改名)
        store2.createNote()
        store2.draft = "待办事项 #todo\n买牛奶"
        store2.saveNow(id: store2.selectedId!)
        let todoId = require(store2.notes.first { $0.title == "待办事项 #todo" }?.id, "待办笔记")
        let welcomeId = require(store2.notes.first { $0.title == "欢迎使用闪记" }?.id, "欢迎笔记")
        store2.togglePin(welcomeId)
        check(store2.isPinned(welcomeId) && store2.notes[0].id == welcomeId,
              "置顶排序:置顶条目越到最前")
        let store3 = NoteStore(directory: dir, defaults: defaults)
        store3.showsSaveFailureAlert = false
        check(store3.isPinned(welcomeId), "置顶持久化(重启恢复)")
        store3.togglePin(welcomeId)
        check(!store3.isPinned(welcomeId), "取消置顶")

        // 8) flomo 式随机回顾:跳到另一条
        let cur = store3.selectedId!
        let picked = store3.reviewRandom()
        check(picked != nil && picked != cur, "随机回顾跳到另一条")

        // 9) 全部备份:zip 生成且非空
        let zipURL = dir.appendingPathComponent("backup-test.zip")
        let zipped = store3.exportBackupSync(to: zipURL)
        let size = (try? fm.attributesOfItem(atPath: zipURL.path))
            .flatMap { $0[.size] as? Int } ?? 0
        check(zipped && size > 0, "全部备份 ZIP 生成")

        // 10) 回归:恢复版本前强制存档当前内容(#2)
        store3.select(todoId)
        store3.draft = "v1 初始"
        store3.saveNow(id: todoId)
        store3.draft = String(repeating: "v2 大改,", count: 120)   // 大改 → 快照 v1
        store3.saveNow(id: todoId)
        let latest = store3.draft + "改"                            // 小改 → 不快照
        store3.draft = latest
        store3.saveNow(id: todoId)
        let beforeRestore = store3.historyEntries(id: todoId).count
        let revision = require(store3.historyEntries(id: todoId).first, "待办笔记历史")
        let restored = store3.restore(revision, noteId: todoId)
        let afterRestore = store3.historyEntries(id: todoId)
        check(restored && afterRestore.count == beforeRestore + 1,
              "回归#2:恢复前强制存档(数量+1)")
        check(afterRestore.contains { $0.content == latest },
              "回归#2:v3 未丢失(进快照)")

        // 11) 回归:点开头标题重启后可见(#5)
        store3.createNote()
        store3.draft = ".config 备忘\n藏起来的笔记"
        store3.saveNow(id: store3.selectedId!)
        let store4 = NoteStore(directory: dir, defaults: defaults)
        store4.showsSaveFailureAlert = false
        check(store4.notes.contains { $0.id.hasPrefix("config 备忘") },
              "回归#5:点开头标题可见(已去前导点)")

        // 12) 回归:标签过滤残留自动解除(#6)
        store4.createNote()
        store4.draft = "唯一的 #唯一标签x 笔记"
        store4.saveNow(id: store4.selectedId!)
        store4.tagFilter = "唯一标签x"
        check(store4.visibleNotes.count == 1, "回归#6:过滤生效")
        store4.trashHandler = { url in try fm.removeItem(at: url) }
        store4.deleteSelected()
        check(store4.tagFilter == nil, "回归#6:过滤源删光后自动解除")

        // 13) 回归:切换笔记不再卡「保存中…」(#7)
        store4.select(store4.notes.first!.id)
        let statusAfterSelect = store4.saveStatus
        store4.scheduleSave()
        check(statusAfterSelect.hasPrefix("已打开") && store4.saveStatus == statusAfterSelect,
              "回归#7:无改动不卡「保存中…」")

        // 14) 回归:外部编辑被吸收而不被覆盖(#3)
        let extId = store4.notes.first!.id
        let extURL = dir.appendingPathComponent(extId + ".md")
        try? "外部编辑器改的内容".write(to: extURL, atomically: true, encoding: .utf8)
        store4.draft = store4.draft   // 不动草稿
        store4.syncExternalEdits()
        check(store4.draft == "外部编辑器改的内容",
              "回归#3:外部编辑静默采用")
        store4.draft = "我改了草稿"   // 本地有未保存编辑时不覆盖
        try? "外部又改了".write(to: extURL, atomically: true, encoding: .utf8)
        store4.syncExternalEdits()
        check(store4.draft == "我改了草稿", "回归#3:本地有编辑时不覆盖")
        check(!store4.flushPendingSave() && store4.canSaveDraftCopy &&
              (try? String(contentsOf: extURL, encoding: .utf8)) == "外部又改了",
              "外部冲突阻止写盘，保留磁盘版本")
        store4.saveDraftCopy()
        let copyURL = store4.currentNote?.url
        check(store4.selectedId != extId && store4.draft == "我改了草稿" &&
              copyURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } == "我改了草稿" &&
              (try? String(contentsOf: extURL, encoding: .utf8)) == "外部又改了",
              "冲突草稿可另存，原笔记保持不变")
        try? "未选中笔记的新内容".write(to: extURL, atomically: true, encoding: .utf8)
        store4.select(extId)
        check(store4.draft == "未选中笔记的新内容", "选中笔记时重新读盘")

        // 15) 回归:写盘失败明示 + 恢复可写后重试成功(#1)
        let rwId = store4.selectedId!
        store4.draft = "基线内容"
        store4.saveNow(id: rwId)
        try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        store4.draft = "写不进去的内容"
        store4.saveNow(id: rwId)
        check(store4.saveStatus.hasPrefix("保存失败"), "回归#1:写失败明示(不再假装已保存)")
        check(!store4.select(store4.notes.first { $0.id != rwId }!.id) &&
              store4.selectedId == rwId && store4.draft == "写不进去的内容",
              "保存失败时拒绝切换并保留草稿")
        var trashCalls = 0
        store4.trashHandler = { _ in trashCalls += 1 }
        store4.deleteSelected()
        check(trashCalls == 0 && store4.draft == "写不进去的内容", "保存失败时拒绝删除")
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        store4.saveNow(id: rwId)   // 下次键入/退出会自动重试,这里直接触发
        check(store4.saveStatus.hasPrefix("已保存"), "回归#1:恢复可写后重试成功")

        // 16) 回归:删除失败不丢数据(#4)
        store4.trashHandler = { _ in throw NSError(domain: "test", code: 1) }
        let delCount = store4.notes.count
        store4.deleteSelected()
        check(store4.notes.count == delCount && store4.saveStatus.hasPrefix("删除失败"),
              "回归#4:废纸篓失败则不删除")

        // 17) 恢复失败、历史迁移、编码异常和备份范围
        let isolated = dir.appendingPathComponent("isolated", isDirectory: true)
        let library = isolated.appendingPathComponent("notes", isDirectory: true)
        try! fm.createDirectory(at: library, withIntermediateDirectories: true)
        let oldName = library.appendingPathComponent("未命名.md")
        try! "旧正文".write(to: oldName, atomically: true, encoding: .utf8)
        let encoded = library.appendingPathComponent("UTF-16.md")
        let originalBytes = Data([0xFF, 0xFE, 0x31, 0x00, 0x32, 0x00])
        try! originalBytes.write(to: encoded)
        let store5 = NoteStore(directory: library, defaults: defaults)
        store5.showsSaveFailureAlert = false
        store5.select("未命名")
        store5.draft = "正式标题\n新正文 #仅此标签"
        check(store5.flushPendingSave() && store5.selectedId == "正式标题" &&
              store5.historyEntries(id: "正式标题").map(\.content) == ["旧正文"] &&
              store5.historyEntries(id: "未命名").isEmpty,
              "首次改名时历史跟随正文")
        let noteURL = library.appendingPathComponent("正式标题.md")
        let historyURL = library.appendingPathComponent(".history/正式标题")
        let historyAside = isolated.appendingPathComponent("history-original")
        let entry = require(store5.historyEntries(id: "正式标题").first, "改名后的笔记历史")
        try! fm.moveItem(at: historyURL, to: historyAside)
        try! Data().write(to: historyURL)
        store5.draft = "还没保存的草稿"
        check(!store5.restore(entry, noteId: "正式标题") &&
              store5.draft == "还没保存的草稿" &&
              (try? String(contentsOf: noteURL, encoding: .utf8)) == "正式标题\n新正文 #仅此标签",
              "快照写入失败时，恢复保留磁盘版本和草稿")
        try! fm.removeItem(at: historyURL)
        try! fm.moveItem(at: historyAside, to: historyURL)
        store5.tagFilter = "仅此标签"
        check(store5.restore(entry, noteId: "正式标题") && store5.draft == "旧正文" &&
              store5.historyEntries(id: "正式标题").contains { $0.content == "还没保存的草稿" } &&
              store5.historyEntries(id: "正式标题").contains { $0.content == "正式标题\n新正文 #仅此标签" },
              "恢复成功时，未保存草稿和磁盘版本都进入历史")
        check(store5.tagFilter == nil, "正文失去最后一个标签后自动解除筛选")
        store5.select("UTF-16")
        check(!store5.isCurrentNoteEditable, "无法解码的 Markdown 以只读状态打开")
        check(store5.createNote() && store5.selectedId == "未命名" &&
              store5.historyEntries(id: "未命名").isEmpty && (try? Data(contentsOf: encoded)) == originalBytes,
              "新建保留无法解码的原文件，新笔记也不继承旧快照")

        let unrelated = isolated.appendingPathComponent("outside.md")
        try! "目录外的测试内容".write(to: unrelated, atomically: true, encoding: .utf8)
        try! fm.createSymbolicLink(at: library.appendingPathComponent("linked.md"), withDestinationURL: unrelated)
        try! fm.createSymbolicLink(at: library.appendingPathComponent(".history/linked"), withDestinationURL: historyAside)
        try! fm.createSymbolicLink(at: historyURL.appendingPathComponent("linked.md"), withDestinationURL: unrelated)
        let backup = library.appendingPathComponent("backup.zip")
        let attachments = library.appendingPathComponent("attachments", isDirectory: true)
        try! fm.createDirectory(at: attachments, withIntermediateDirectories: false)
        try! Data([42]).write(to: attachments.appendingPathComponent("trace.zip"))
        try! Data([42]).write(to: library.appendingPathComponent("闪记备份-old-marker.zip"))
        store5.togglePin("正式标题")
        let backupsCreated = store5.exportBackupSync(to: backup) && store5.exportBackupSync(to: backup)
        let listZip = Process()
        let output = Pipe()
        listZip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        listZip.arguments = ["-Z1", backup.path]
        listZip.standardOutput = output
        try! listZip.run()
        let names = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        listZip.waitUntilExit()
        check(backupsCreated && listZip.terminationStatus == 0 && names.contains("UTF-16.md") &&
              names.contains(".pins.json") && names.contains(".history/") && names.contains("attachments/trace.zip") &&
              !names.contains("linked") && !names.contains("backup.zip") && !names.contains("old-marker.zip"),
              "备份保留笔记、历史、置顶和附件，排除符号链接及旧备份")
        let occupied = isolated.appendingPathComponent("occupied.zip", isDirectory: true)
        try! fm.createDirectory(at: occupied, withIntermediateDirectories: false)
        let keep = occupied.appendingPathComponent("keep")
        try! Data([42]).write(to: keep)
        check(!store5.exportBackupSync(to: occupied) && (try? Data(contentsOf: keep)) == Data([42]),
              "无法替换备份目标时保留原目标")

        // 18) 编辑器样式解析(纯逻辑;EditorStyle.swift)
        func eq(_ a: NSRange, _ loc: Int, _ len: Int) -> Bool { a.location == loc && a.length == len }
        let h = MarkdownParser.line("# 一级标题", isTitle: false)
        check(h.kind == .heading(1) && h.dimMarks.count == 1 && eq(h.dimMarks[0], 0, 1), "解析:ATX 标题")
        check(MarkdownParser.line("会议纪要 #工作", isTitle: true).kind == .title, "解析:首行为标题")
        check(MarkdownParser.line("会议纪要", isTitle: false).kind == .plain, "解析:普通行")
        let box = MarkdownParser.line("- [ ] 买牛奶", isTitle: false)
        check(box.kind == .checklist(checked: false) && eq(box.hiddenMarks[0], 0, 6)
              && eq(box.checkbox!, 2, 3) && box.hangIndentAt == 6 && box.prefix == "- [ ] ", "解析:未勾选清单")
        check(MarkdownParser.line("- [X] 已完成", isTitle: false).kind == .checklist(checked: true), "解析:已勾选清单")
        let bu = MarkdownParser.line("* 事项", isTitle: false)
        check(bu.kind == .bullet && eq(bu.hiddenMarks[0], 0, 2) && bu.prefix == "* ", "解析:无序列表")
        let nu = MarkdownParser.line("1. 第一", isTitle: false)
        check(nu.kind == .numbered(1) && nu.hangIndentAt == 3 && nu.prefix == "1. ", "解析:有序列表")
        let ind = MarkdownParser.line("    - 缩进项", isTitle: false)
        check(ind.kind == .bullet && ind.hiddenMarks[0].location == 4, "解析:列表前有缩进")
        let qt = MarkdownParser.line("> 引用", isTitle: false)
        check(qt.kind == .quote && eq(qt.dimMarks[0], 0, 1), "解析:引用")
        check(MarkdownParser.line("---", isTitle: false).kind == .rule
              && MarkdownParser.line("* * *", isTitle: false).kind == .rule
              && MarkdownParser.line("- - -", isTitle: false).kind == .rule, "解析:分隔线")
        check(MarkdownParser.line("```swift", isTitle: false).kind == .codeFence
              && MarkdownParser.line("~~~", isTitle: false).kind == .codeFence, "解析:代码围栏")
        check(MarkdownParser.line("- [x] done", isTitle: true).kind == .checklist(checked: true), "解析:清单行不当标题放大")
        check(MarkdownParser.line("a-b 不是列表", isTitle: false).kind == .plain, "解析:行中短横不是列表")

        func kinds(_ s: String) -> [String] {
            MarkdownParser.inline(s).map { c -> String in
                switch c.kind {
                case .code: return "code"
                case .bold: return "bold"
                case .italic: return "italic"
                case .strike: return "strike"
                case .link(let u): return "link(\(u))"
                }
            }
        }
        check(kinds("**粗** *斜* ~~删~~ `码`") == ["code", "bold", "italic", "strike"], "行内:代码优先,其后粗/斜/删")
        let li = MarkdownParser.inline("[苹果](https://apple.com)")
        check(li.count == 1 && li[0].kind == .link("https://apple.com") && eq(li[0].dimMarks[0], 0, 1)
              && eq(li[0].hiddenMarks[0], 3, 20), "行内:Markdown 链接隐藏地址")
        check(kinds("看 https://example.com/a 和 www.apple.com") == ["link(https://example.com/a)", "link(https://www.apple.com)"],
              "行内:裸链接自动识别")
        check(kinds("`**a**`") == ["code"], "行内:代码里的星号不当加粗")
        check(kinds("a*b*c 2*3*4") == [], "行内:夹在文字/数字间的星号不当斜体")
        check(kinds("普通文字,没有标记") == [] && kinds("一句带句号的话.") == [], "行内:普通文本无样式")

        let doc = "\n\n  标题  \n正文\n```js\ncode\n```\n- [ ] 事项\n"
        let ns = doc as NSString
        let tr = require(MarkdownParser.titleRange(in: ns), "标题范围")
        check(eq(tr, 2, 6), "标题:取首个非空行(含首尾空白)")
        let long = String(repeating: "长", count: 61) + "\n正文"
        check(MarkdownParser.titleRange(in: long as NSString) == nil, "标题:超长首行不放大")
        let cb = MarkdownParser.codeBlocks(in: ns)
        check(cb.count == 1 && ns.substring(with: cb[0]) == "code", "代码块:围栏之间的行")
        let unclosed = "```js\ncode\n更多" as NSString
        let cb2 = MarkdownParser.codeBlocks(in: unclosed)
        check(cb2.count == 1 && unclosed.substring(with: cb2[0]) == "code\n更多", "代码块:未闭合围栏到文末为止")
        check(MarkdownParser.lineRanges(in: ns).count == 8, "分行:不含换行符,数量正确")

        // 19) 状态文案分类(底栏改造:正常保存不打扰,出错必须常驻)
        check(statusTone("") == .silent && statusTone("已打开 · 20:17") == .silent, "状态:空与「已打开」不显示")
        check(statusTone("保存中…") == .brief && statusTone("已保存 20:17") == .brief
              && statusTone("已同步外部修改 20:17") == .brief && statusTone("草稿已另存为新笔记") == .brief
              && statusTone("已导出 20:17") == .brief && statusTone("已备份 20:17") == .brief, "状态:正常流程短暂显示")
        check(statusTone("保存失败：磁盘已满") == .alert && statusTone("恢复失败：无法创建快照") == .alert
              && statusTone("已保存 20:17 · 重命名失败") == .alert
              && statusTone("正文已移到废纸篓 · 历史快照仍保留在原目录") == .alert
              && statusTone("无法读取此笔记，请检查文件权限或 UTF-8 编码") == .alert
              && statusTone("备份失败") == .alert && statusTone("从没见过的新状态") == .brief
              && statusTone("已恢复") == .brief, "状态:失败类常驻,其余短暂显示")

        // 20) 外观设置:默认值、持久化、非法值回退
        let lookSuite = "shanji-look-\(UUID().uuidString)"
        let lookDefaults = UserDefaults(suiteName: lookSuite)!
        defer { lookDefaults.removePersistentDomain(forName: lookSuite) }
        let look = EditorSettings(defaults: lookDefaults)
        check(look.themeID == "paper" && look.fontID == NoteFont.rounded.rawValue && look.fontSize == 16
              && look.lineSpacing == 7 && EditorTheme.all.count == 4, "外观:默认暖纸/圆润/16/7")
        look.themeID = "mono"; look.fontID = NoteFont.serif.rawValue; look.fontSize = 18; look.lineSpacing = 3
        let look2 = EditorSettings(defaults: lookDefaults)
        check(look2.themeID == "mono" && look2.fontID == NoteFont.serif.rawValue && look2.fontSize == 18
              && look2.lineSpacing == 3 && look2.theme.name == "黑白", "外观:重启后保留")
        lookDefaults.set("no-such-theme", forKey: EditorSettings.themeKey)
        lookDefaults.set("no-such-font", forKey: EditorSettings.fontKey)
        lookDefaults.set(99.0, forKey: EditorSettings.sizeKey)
        lookDefaults.set(-5.0, forKey: EditorSettings.spacingKey)
        let look3 = EditorSettings(defaults: lookDefaults)
        check(look3.themeID == "paper" && look3.fontID == NoteFont.rounded.rawValue && look3.fontSize == 16
              && look3.lineSpacing == 7, "外观:非法值回退到默认")
        var contrastOK = true
        for t in EditorTheme.all {
            for p in [t.light, t.dark] {
                contrastOK = contrastOK && Self.contrastRatio(p.background, p.text) >= 7
                    && Self.contrastRatio(p.background, p.accent) >= 3
                    && Self.contrastRatio(p.background, p.secondary) >= 3
            }
        }
        check(contrastOK, "外观:四套主题文字与背景对比度达标")

        if failures.isEmpty {
            print("✅ 全部 \(passed) 项测试通过")
        } else {
            print("❌ \(failures.count) 项失败:")
            for f in failures { print("   - \(f)") }
            exit(1)
        }
    }

    /// WCAG 对比度(两色都按 sRGB 分量算相对亮度)
    static func contrastRatio(_ a: NSColor, _ b: NSColor) -> Double {
        func luminance(_ c: NSColor) -> Double {
            guard let c = c.usingColorSpace(.sRGB) else { return 1 }
            func linear(_ v: CGFloat) -> Double {
                let v = Double(v)
                return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
        }
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}
