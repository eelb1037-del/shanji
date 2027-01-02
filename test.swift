// 闪记 — 逻辑测试(数据层,不依赖 UI)
// 卫生:UserDefaults/废纸篓全部注入,不碰真实环境;失败累计汇报,不因单条中断

import Foundation
import AppKit
import SwiftUI

@main
struct RunTests {
    @MainActor
    static func main() {
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("shanji-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: dir) }
        // 失败时直接 exit,不走 defer:退出前自己把测试目录清掉,别在临时目录里留一个 shanji-test-*
        func failExit() -> Never {
            try? fm.removeItem(at: dir)
            exit(1)
        }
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
                failExit()
            }
            return value
        }

        log("运行闪记逻辑测试…")
        let defaults = MemoryDefaults()

        // 1) 纯文本工具
        check(extractTags(from: "记录 #工作 与 #生活,再来一个 #工作,以及 #todo-2") == ["工作", "生活", "todo-2"],
              "标签解析:中文/英文/去重")
        check(extractTags(from: "C# 不是标签,井号后是空格也不算,https://a.com#section 也不是") == [],
              "标签解析:误判排除(C#、空格、URL 锚点)")
        check(extractTags(from: "颜色 #ffffff 不算标签,但 #真标签 算") == ["真标签"],
              "标签解析:十六进制色值排除")
        check(extractTags(from: "```\n#代码块里的标签\n```\n正文 #真标签") == ["真标签"],
              "标签解析:跳过围栏代码块")
        // 搜索匹配走字节级快速路径,结论必须与按字符比较的 contains 完全一致(含 NFC/NFD、表情、谚文)
        let searchPairs: [(String, String)] = [
            ("第 3 条笔记:性能基线与测量方法 #工作", "性能"), ("第 3 条笔记:性能基线", "量方"), ("今天把性能基线建起来了", "zzzz"),
            ("abc Def GHI", "def g"), ("abc Def GHI", "DEF G"), ("Café au lait", "café"), ("Cafe\u{301} au lait", "café"),
            ("Cafe\u{301} au lait", "cafe"), ("e\u{301}x", "e"), ("naïve résumé", "NAÏVE"), ("Straße", "STRASSE"),
            ("会议:10:30", ":10"), ("「引用」", "引用」"), ("中文,标点。", ",标点。"), ("🇨🇳 中国", "🇳"), ("🇨🇳 中国", "中国"),
            ("👨‍👩‍👧 家庭", "👩"), ("한국어 텍스트", "국어"), ("abcd", ""), ("", "a"), ("xxx", "xxx"), ("ab", "abc"),
            ("性能", "性能基"), ("写好 **加粗** 和 `代码`", "加粗** 和"), ("ﬁle", "file"), ("ǅungla", "ǆungla"),
        ]
        for (h, n) in searchPairs {
            check(search(folded(h), contains: folded(n)) == folded(h).contains(folded(n)),
                  "搜索匹配与 contains 一致:「\(n)」∈「\(h)」")
        }
        check(firstNonEmptyLine("\n\n  会议纪要  \n正文") == "会议纪要",
              "标题取首行非空")
        check(firstNonEmptyLine("abc\r\ndef") == "abc",
              "CRLF 归一:标题不拿整篇")
        check(previewLine("标题\n\n  正文第一段 ") == "正文第一段",
              "预览取第二段")
        check(previewLine("标题\n今天把**重点**和`代码`与[链接](https://a.com)整理好") == "今天把重点和代码与链接整理好",
              "预览自动剥离 Markdown 标记")
        check(previewLine("清单\n- [ ] 买牛奶") == "☐ 买牛奶" && previewLine("清单\n- [x] 买咖啡") == "☑ 买咖啡",
              "预览把清单前缀转为方框")
        check(previewLine("标题\n![](.assets/pic.png)") == "[图片]",
              "预览把独立图片转为 [图片]")
        check(displayTitle("周会记录 #工作 #产品", hasTags: true) == "周会记录"
              && displayTitle("#纯标签标题", hasTags: true) == "#纯标签标题",
              "侧栏标题去除末尾重复标签且不清空纯标签标题")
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
        let createdSecondNote = store.createNote()
        check(createdSecondNote && store.notes.count == 2 && store.draft.isEmpty,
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
        check(store2.notes.contains { $0.url.deletingPathExtension().lastPathComponent.hasPrefix("会议纪要") },
              "文件自动按标题命名，noteId 不随 file 改名")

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

        // 7) 置顶:切换 / 排序 / 持久化(使用稳定 noteId，不随 file 改名)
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
        check(store4.notes.contains { $0.url.deletingPathExtension().lastPathComponent.hasPrefix("config 备忘") },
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
        let extURL = require(store4.notes.first { $0.id == extId }?.url, "外部编辑笔记的文件 URL")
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
        // 目录级外部同步：新增、修改、删除
        let extAddedURL = dir.appendingPathComponent("外部新建.md")
        try? "外部新建标题\n同步正文".write(to: extAddedURL, atomically: true, encoding: .utf8)
        store4.syncExternalEdits()
        check(store4.notes.contains { $0.id == "外部新建" && $0.title == "外部新建标题" },
              "目录同步:外部新增 .md 被自动发现")
        try? "外部改过的新标题\n同步正文".write(to: extAddedURL, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: extAddedURL.path)
        store4.syncExternalEdits()
        check(store4.notes.contains { $0.id == "外部新建" && $0.title == "外部改过的新标题" },
              "目录同步:非当前笔记外部修改被刷新")
        try? fm.removeItem(at: extAddedURL)
        store4.syncExternalEdits()
        check(!store4.notes.contains { $0.id == "外部新建" },
              "目录同步:外部删除 .md 从列表移除")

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
        check(store5.flushPendingSave() && store5.selectedId == "未命名" &&
              store5.currentNote?.url.lastPathComponent == "正式标题.md" &&
              store5.historyEntries(id: "未命名").map(\.content) == ["旧正文"] &&
              store5.historyEntries(id: "正式标题").isEmpty,
              "首次改名只更新 file，noteId 与历史保持稳定")
        let noteURL = require(store5.currentNote?.url, "改名后的正文 URL")
        let historyURL = library.appendingPathComponent(".history/未命名")
        let historyAside = isolated.appendingPathComponent("history-original")
        let entry = require(store5.historyEntries(id: "未命名").first, "改名后的笔记历史")
        try! fm.moveItem(at: historyURL, to: historyAside)
        try! Data().write(to: historyURL)
        store5.draft = "还没保存的草稿"
        check(!store5.restore(entry, noteId: "未命名") &&
              store5.draft == "还没保存的草稿" &&
              (try? String(contentsOf: noteURL, encoding: .utf8)) == "正式标题\n新正文 #仅此标签",
              "快照写入失败时，恢复保留磁盘版本和草稿")
        try! fm.removeItem(at: historyURL)
        try! fm.moveItem(at: historyAside, to: historyURL)
        store5.tagFilter = "仅此标签"
        check(store5.restore(entry, noteId: "未命名") && store5.draft == "旧正文" &&
              store5.historyEntries(id: "未命名").contains { $0.content == "还没保存的草稿" } &&
              store5.historyEntries(id: "未命名").contains { $0.content == "正式标题\n新正文 #仅此标签" },
              "恢复成功时，未保存草稿和磁盘版本都进入历史")
        check(store5.tagFilter == nil, "正文失去最后一个标签后自动解除筛选")
        store5.select("UTF-16")
        check(!store5.isCurrentNoteEditable, "无法解码的 Markdown 以只读状态打开")
        let oldHistoryCount = store5.historyEntries(id: "未命名").count
        check(store5.createNote() && store5.selectedId != "未命名" &&
              store5.historyEntries(id: store5.selectedId!).isEmpty &&
              store5.historyEntries(id: "未命名").count == oldHistoryCount &&
              (try? Data(contentsOf: encoded)) == originalBytes,
              "新建保留无法解码的原文件，新稳定 ID 也不继承旧快照")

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
        store5.togglePin("未命名")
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

        // 17b) 切换笔记目录、带标题新建、图片附件存取与路径穿越防护
        let altDir = dir.appendingPathComponent("alt-notes", isDirectory: true)
        let folderDefaults = MemoryDefaults()
        let store6 = NoteStore(directory: dir.appendingPathComponent("orig-notes", isDirectory: true), defaults: folderDefaults)
        store6.showsSaveFailureAlert = false
        check(store6.createNote(titled: "快速新建标题") && store6.currentNote?.title == "快速新建标题",
              "快速跳转:带标题新建笔记并自动命名")
        let fakePNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let relAsset = store6.saveImageAsset(fakePNG)
        check(relAsset?.hasPrefix(".assets/img-") == true
              && relAsset.flatMap { store6.resolveAssetURL($0) } != nil
              && store6.resolveAssetURL("../../etc/passwd") == nil,
              "图片附件:存到 .assets/ 且拦截路径穿越")
        check(store6.switchFolder(to: altDir) && store6.folder.standardizedFileURL == altDir.standardizedFileURL
              && folderDefaults.string(forKey: NoteStore.customFolderKey) == altDir.standardizedFileURL.path,
              "切换目录:更新路径并持久化偏好")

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
        check(nu.kind == .numbered(1) && nu.hangIndentAt == 3 && nu.prefix == "1. "
              && eq(nu.hiddenMarks[0], 0, 3), "解析:有序列表")
        let ind = MarkdownParser.line("    - 缩进项", isTitle: false)
        check(ind.kind == .bullet && eq(ind.hiddenMarks[0], 0, 6) && ind.leading == "    "
              && ind.hangIndentAt == 6, "解析:列表前有缩进(缩进随前缀一起隐藏)")
        let qt = MarkdownParser.line("  > 引用", isTitle: false)
        check(qt.kind == .quote && eq(qt.hiddenMarks[0], 0, 4) && qt.prefix == "> ", "解析:引用")
        check(MarkdownParser.line("---", isTitle: false).kind == .rule
              && MarkdownParser.line("* * *", isTitle: false).kind == .rule
              && MarkdownParser.line("- - -", isTitle: false).kind == .rule, "解析:分隔线")
        let fence = MarkdownParser.line("```swift", isTitle: false)
        check(fence.kind == .codeFence && eq(fence.hiddenMarks[0], 0, 8)
              && MarkdownParser.line("~~~", isTitle: false).kind == .codeFence, "解析:代码围栏(整行可隐藏)")
        check(MarkdownParser.line("- [x] done", isTitle: true).kind == .checklist(checked: true), "解析:清单行不当标题放大")
        check(MarkdownParser.line("> 引用开头", isTitle: true).kind == .quote, "解析:引用行不当标题放大")
        check(MarkdownParser.line("a-b 不是列表", isTitle: false).kind == .plain, "解析:行中短横不是列表")
        let imgText = "![架构图](.assets/a.png)"
        let imgLine = MarkdownParser.line(imgText, isTitle: false)
        check(imgLine.kind == .image(alt: "架构图", path: ".assets/a.png") && eq(imgLine.hiddenMarks[0], 0, (imgText as NSString).length),
              "解析:独立图片行整行可隐藏")

        func kinds(_ s: String) -> [String] {
            MarkdownParser.inline(s).map { c -> String in
                switch c.kind {
                case .code: return "code"
                case .bold: return "bold"
                case .italic: return "italic"
                case .strike: return "strike"
                case .link(let u): return "link(\(u))"
                case .tag(let t): return "tag(\(t))"
                }
            }
        }
        check(kinds("**粗** *斜* ~~删~~ `码`") == ["code", "bold", "italic", "strike"], "行内:代码优先,其后粗/斜/删")
        check(kinds("记录 #工作 和 #ffffff") == ["tag(工作)"], "行内:标签高亮且排除十六进制色值")
        let li = MarkdownParser.inline("[苹果](https://apple.com)")
        check(li.count == 1 && li[0].kind == .link("https://apple.com") && li[0].hiddenMarks.count == 2
              && eq(li[0].hiddenMarks[0], 0, 1) && eq(li[0].hiddenMarks[1], 3, 20), "行内:Markdown 链接收起左右标记与地址")
        // 系统的链接识别器给 www. 开头的地址补的协议和结尾斜杠因 macOS 版本而异,
        // 只校验识别出了两处、地址主体是对的
        let bareText = "看 https://example.com/a 和 www.apple.com"
        let bare = kinds(bareText)
        check(bare.count == 2 && bare[0].contains("://example.com/a") && bare[1].contains("://www.apple.com"),
              "行内:裸链接自动识别")
        check(MarkdownParser.inline(bareText, detected: MarkdownParser.detectLinks(in: bareText)) == MarkdownParser.inline(bareText),
              "行内:现成的裸链接识别结果可以直接交给解析,和当场识别一样")
        check(MarkdownParser.inline("看 https://example.com/a", detected: []).isEmpty, "行内:裸链接结果由调用方给,给了空就不自己识别")
        check(kinds("`**a**`") == ["code"], "行内:代码里的星号不当加粗")
        check(kinds("a*b*c 2*3*4") == [], "行内:夹在文字/数字间的星号不当斜体")
        let zhBold = MarkdownParser.inline("这是**重点**内容")
        check(zhBold.count == 1 && zhBold[0].kind == .bold && eq(zhBold[0].range, 2, 6), "行内:汉字之间紧贴的加粗也算")
        let zhItalic = MarkdownParser.inline("中文*斜体*中文")
        check(zhItalic.count == 1 && zhItalic[0].kind == .italic && eq(zhItalic[0].range, 2, 4), "行内:汉字之间紧贴的斜体也算")
        check(kinds("snake_case_name 和 file_name_v2") == [], "行内:拉丁词内的下划线不当斜体")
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
        let lookDefaults = MemoryDefaults()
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
                // 次要文字和强调色会用在 10~12pt 的小字上,按正文的标准要求 4.5
                contrastOK = contrastOK && Self.contrastRatio(p.background, p.text) >= 7
                    && Self.contrastRatio(p.background, p.accent) >= 4.5
                    && Self.contrastRatio(p.background, p.secondary) >= 4.5
                    && Self.contrastRatio(p.sidebar, p.text) >= 4.5
            }
        }
        check(contrastOK, "外观:四套主题文字与背景对比度达标")

        // 21) 编辑器行为(离屏窗口里用程序模拟按键/点击;不依赖真实鼠标键盘)
        runEditorBehaviorTests(check: { cond, name, actual in
            if cond {
                passed += 1
                log("  ✓ \(name)")
            } else {
                failures.append(name)
                log("  ❌ \(name)  实际: \(actual())")
            }
        })

        // 22) 回归:一轮代码审查里属实的问题(2026-12)
        // 标签统计和编辑器是同一套规则:行内代码、围栏代码块里的井号词不算标签
        check(extractTags(from: "行内代码里的 `#todo` 不算,正文里的 #真标签 才算") == ["真标签"],
              "标签解析:行内代码里的井号词不算标签")
        check(extractTags(from: "~~~\n#波浪围栏里的标签\n~~~\n正文 #真标签") == ["真标签"],
              "标签解析:跳过 ~~~ 围栏代码块")
        check(extractTags(from: "```bash\necho '#围栏里'\n```\n#外面 #外面 #ffffff") == ["外面"],
              "标签解析:``` 围栏里的标签不算,去重并排除色值")
        // 对照组:编辑器逐行解析非代码行得到的标签
        func editorTags(_ text: String) -> [String] {
            let ns = text as NSString
            let code = MarkdownParser.codeBlocks(in: ns)
            var seen = Set<String>()
            var result: [String] = []
            for r in MarkdownParser.lineRanges(in: ns) {
                let line = ns.substring(with: r)
                let t = line.trimmingCharacters(in: .whitespaces)
                guard !MarkdownParser.isFence(t), !code.contains(where: { NSIntersectionRange($0, r).length > 0 }) else { continue }
                for style in MarkdownParser.inline(line, detected: MarkdownParser.detectLinks(in: line)) {
                    if case .tag(let tag) = style.kind, seen.insert(tag).inserted { result.append(tag) }
                }
            }
            return result
        }
        let tagSamples = [
            "周会 #工作\n- [ ] 跟进 #todo\n`#不是` 和 [链接](https://a.com/x#fragment \"#也不是\")\n> 引用里的 #引用标签",
            "```\n#代码里\n```\n标题行 #标题\n~~~python\n#x = 1\n~~~\n尾行 #尾",
            "没有井号的一段。\nC# 和 https://a.com#anchor 都不算",
        ]
        check(tagSamples.allSatisfy { extractTags(from: $0) == editorTags($0) }, "标签解析:与编辑器的行内解析结果一致")
        // 再随机拼 4000 段:标签、反引号、方括号、加粗、围栏的各种组合,和逐行解析逐一对得上
        var seed: UInt64 = 20261220
        func nextRandom() -> UInt64 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return seed }
        let pieces = ["#a", "#bb", "#fff", "#工作", "`", "``", "[", "](x)", "**", "~~", "x", " ", "\n", "```", "~~~",
                      "\\[", "#", "a#b", "é#ü", "(`", ")", "[x](y"]
        var mismatch: String?
        for _ in 0..<4000 {
            let count = Int(nextRandom() % 9) + 1
            var text = ""
            for _ in 0..<count {
                let pick = Int(nextRandom() % UInt64(pieces.count))
                text += pieces[pick]
            }
            if extractTags(from: text) != editorTags(text) { mismatch = text; break }
        }
        check(mismatch == nil, "标签解析:随机拼出的 4000 段文本上与逐行解析一致"
                + (mismatch.map { "；不一致:\($0.debugDescription) → \(extractTags(from: $0)) 对 \(editorTags($0))" } ?? ""))

        // 搜索:İ(U+0130)完整小写后是「i + 上面的点」两个字素,字节路径会在字素内部命中,和 contains 不一致;
        // 更要紧的是搜 istanbul 找不到「İstanbul」
        let dotted = folded("去 İstanbul 开会")
        check(search(dotted, contains: "i") == dotted.contains("i") && search(dotted, contains: "istanbul"),
              "搜索:「İstanbul」能被 istanbul 搜到,搜 i 的结论与 contains 一致")

        // 删除的目标必须是确认的那一条。当前笔记在磁盘上被别的工具删掉、应用还没同步时,
        // 保存前的同步会把选中项换成另一条——删除不能落到那一条上
        let driftDir = dir.appendingPathComponent("drift", isDirectory: true)
        try! fm.createDirectory(at: driftDir, withIntermediateDirectories: true)
        var trashedFiles: [String] = []
        let driftDefaults = MemoryDefaults()
        let drift = NoteStore(directory: driftDir, defaults: driftDefaults)
        drift.showsSaveFailureAlert = false
        drift.trashHandler = { url in trashedFiles.append(url.lastPathComponent); try fm.removeItem(at: url) }
        drift.createNote(titled: "甲")
        drift.createNote(titled: "乙")
        let driftBURL = require(drift.currentNote?.url, "删除测试的乙文件 URL")
        check(drift.currentNote?.title == "乙" && fm.fileExists(atPath: driftDir.appendingPathComponent("甲.md").path), "删除:准备工作(选中「乙」)")
        try! fm.removeItem(at: driftBURL)
        drift.deleteSelected()
        check(trashedFiles.isEmpty && fm.fileExists(atPath: driftDir.appendingPathComponent("甲.md").path),
              "删除:选中的笔记已被外部删掉时,不动别的笔记")

        // 读不了笔记目录(权限被收回、磁盘没挂载):同步不能把列表清空,要说明原因
        let countBeforeBlindSync = drift.notes.count
        let selectionBeforeBlindSync = drift.selectedId
        try! fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: driftDir.path)
        drift.syncExternalEdits()
        try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: driftDir.path)
        check(drift.notes.count == countBeforeBlindSync && drift.selectedId == selectionBeforeBlindSync
              && (drift.folderError ?? "").hasPrefix("读取笔记目录失败"),
              "同步:目录读不了时列表保持原样,并给出原因")
        drift.syncExternalEdits()
        check(drift.folderError == nil, "同步:目录恢复可读后提示消失")
        try! fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: driftDir.path)
        drift.reloadNotes()
        let draftAfterBlindReload = drift.draft
        try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: driftDir.path)
        check(drift.folderError != nil && drift.notes.count == countBeforeBlindSync
              && drift.selectedId == selectionBeforeBlindSync && !draftAfterBlindReload.isEmpty,
              "重新读取:目录读不了时列表、选中项、草稿都保持原样")
        drift.reloadNotes()
        check(drift.folderError == nil && drift.notes.count == countBeforeBlindSync
              && drift.selectedId == selectionBeforeBlindSync && drift.draft == draftAfterBlindReload,
              "重新读取:目录恢复后读得回来,接着选中原来那条")

        // 切换到一个只有写权限的目录(列不出文件):拒绝切换,目录偏好不变
        let locked = dir.appendingPathComponent("locked", isDirectory: true)
        try! fm.createDirectory(at: locked, withIntermediateDirectories: true)
        try! fm.setAttributes([.posixPermissions: 0o300], ofItemAtPath: locked.path)
        let folderBeforeSwitch = drift.folder.standardizedFileURL
        let switchedToLocked = drift.switchFolder(to: locked)
        try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        check(!switchedToLocked && drift.folder.standardizedFileURL == folderBeforeSwitch
              && driftDefaults.string(forKey: NoteStore.customFolderKey) == nil
              && drift.notes.count == countBeforeBlindSync && drift.saveStatus.hasPrefix("切换目录失败"),
              "切换目录:目标目录读不了时拒绝切换,偏好和列表都不变")

        // 启动时目录就读不了:不能是「还没有笔记」的样子
        let blind = dir.appendingPathComponent("blind", isDirectory: true)
        try! fm.createDirectory(at: blind, withIntermediateDirectories: true)
        try! fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blind.path)
        let blindStore = NoteStore(directory: blind, defaults: MemoryDefaults())
        blindStore.showsSaveFailureAlert = false
        let blindError = blindStore.folderError
        try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: blind.path)
        check(blindStore.notes.isEmpty && (blindError ?? "").hasPrefix("读取笔记目录失败"),
              "启动:目录读不了时给出原因")
        blindStore.syncExternalEdits()
        blindStore.createNote()
        blindStore.draft = "恢复之后写的"
        check(blindStore.folderError == nil && blindStore.notes.count == 1
              && blindStore.saveNow(id: blindStore.selectedId!),
              "启动:目录恢复可读后提示消失,照常新建、保存")

        // 按 id 删(确认对话框上写的那条):删别的笔记时当前笔记保持选中;目标已经不在了就什么都不动
        let otherId = require(drift.notes.first { $0.id != drift.selectedId }?.id, "另一条笔记")
        drift.delete(id: otherId)
        check(trashedFiles.count == 1 && drift.selectedId == selectionBeforeBlindSync
              && drift.notes.map(\.id) == [selectionBeforeBlindSync ?? ""],
              "删除:按 id 删别的笔记,当前笔记保持选中")
        drift.delete(id: "早就删掉的了")
        check(trashedFiles.count == 1 && drift.notes.count == 1, "删除:按 id 删的笔记已经不在了,不动别的")
        drift.createNote()
        drift.draft = "有了标题\n正文"
        drift.deleteSelected()
        check(trashedFiles.last == "有了标题.md" && drift.notes.map(\.id) == [selectionBeforeBlindSync ?? ""]
              && drift.selectedId == selectionBeforeBlindSync
              && !fm.fileExists(atPath: driftDir.appendingPathComponent("未命名.md").path),
              "删除:保存时「未命名」被改成标题名,删的还是同一条")

        // 横幅上的按钮:只看有没有没存上的草稿。删除失败之后没有可重试的保存,横幅要能关
        let afterDeleteFailure = statusBannerActions(unsavedDraft: store4.canSaveDraftCopy)
        check(store4.saveStatus.hasPrefix("删除失败") && !afterDeleteFailure.canRetrySave && afterDeleteFailure.isDismissible,
              "横幅:删除失败时不给「重试」,可以关掉")
        let unsavedBanner = statusBannerActions(unsavedDraft: true)
        check(unsavedBanner.canSaveDraftCopy && unsavedBanner.canRetrySave && !unsavedBanner.isDismissible,
              "横幅:草稿没存上时给「另存草稿」「重试」,不能关掉")

        // 快速跳转的判重:同名笔记排在候选的 12 条之外,也算已有同名笔记
        let manyDir = dir.appendingPathComponent("many", isDirectory: true)
        try! fm.createDirectory(at: manyDir, withIntermediateDirectories: true)
        let base = Date().addingTimeInterval(-1000)
        func write(_ name: String, _ text: String, _ order: Int) throws {
            let url = manyDir.appendingPathComponent("\(name).md")
            try text.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.modificationDate: base.addingTimeInterval(Double(order))], ofItemAtPath: url.path)
        }
        try! write("目标", "目标\n最老的一条", 0)
        for i in 1...13 { try! write("第 \(i) 条", "第 \(i) 条\n正文里提到 目标", i) }
        try! write("TODO", "TODO\n待办 #待办", 20)
        let many = NoteStore(directory: manyDir, defaults: MemoryDefaults())
        let candidates = Array(many.notes.filter { n in
            let q = "目标"
            return n.title.lowercased().contains(q) || n.preview.lowercased().contains(q) || n.tags.contains { $0.lowercased().contains(q) }
        }.prefix(12))
        check(!candidates.contains { $0.title == "目标" }, "快速跳转:准备工作(同名笔记排在候选 12 条之外)")
        check(many.hasNote(titled: "目标") && many.hasNote(titled: " 目标 ") && many.hasNote(titled: "todo")
              && !many.hasNote(titled: "不存在的标题") && !many.hasNote(titled: ""),
              "快速跳转:同名笔记排在候选之外也判得出重复,不分大小写")

        // 快速跳转候选:精确同名提到最前,不被截断;候选匹配与判重同一套 folded 语义
        let exactFirst = many.quickMatches("目标")
        check(exactFirst.first?.title == "目标" && exactFirst.count <= 12,
              "快速跳转:精确同名笔记提升到候选最前")
        try! write("İstanbul", "İstanbul\n城市", 30)
        many.loadAll()
        check(many.quickMatches("istanbul").contains { $0.title == "İstanbul" } && many.hasNote(titled: "istanbul"),
              "快速跳转:候选与判重统一折叠语义(İstanbul 能跳也能判重)")

        // 保存失败有独立状态:普通操作覆盖 saveStatus 不会抹掉警告,成功保存才清除
        let failDir = dir.appendingPathComponent("savefail", isDirectory: true)
        try! fm.createDirectory(at: failDir, withIntermediateDirectories: true)
        let failStore = NoteStore(directory: failDir, defaults: MemoryDefaults())
        failStore.showsSaveFailureAlert = false
        failStore.createNote()
        failStore.draft = "没存上的内容"
        try! fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: failDir.path)
        let savedReadonly = failStore.saveNow(id: failStore.selectedId!)
        try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: failDir.path)
        check(!savedReadonly && failStore.saveFailure?.hasPrefix("保存失败") == true && failStore.canSaveDraftCopy,
              "保存失败:记录独立的警告状态")
        failStore.saveStatus = "已导出 12:00"
        check(failStore.saveFailure != nil && failStore.canSaveDraftCopy,
              "保存失败:导出等普通状态覆盖 saveStatus 后警告仍在")
        check(failStore.saveNow(id: failStore.selectedId!) && failStore.saveFailure == nil,
              "保存失败:重试成功后警告清除")

        // 恢复历史版本失败(目录只读):这时没有未保存的草稿,横幅带「×」,点下去警告要跟着消失。
        // saveFailure 是独立状态,「×」只清 saveStatus 的话关不掉
        let restoreDir = dir.appendingPathComponent("restorefail", isDirectory: true)
        try! fm.createDirectory(at: restoreDir, withIntermediateDirectories: true)
        let restoreStore = NoteStore(directory: restoreDir, defaults: MemoryDefaults())
        restoreStore.showsSaveFailureAlert = false
        restoreStore.createNote()
        check(restoreStore.flushPendingSave(), "恢复失败:准备工作")
        let restoreId = restoreStore.selectedId!
        try! fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: restoreDir.path)
        let restoreResult = restoreStore.restore(HistoryEntry(id: "20000101000000", date: Date(), content: "要恢复成的版本"),
                                                 noteId: restoreId)
        try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: restoreDir.path)
        check(!restoreResult && (restoreStore.saveFailure?.hasPrefix("恢复失败") == true) && !restoreStore.canSaveDraftCopy,
              "恢复失败:没有未保存的草稿时记下警告,横幅可以关")
        restoreStore.dismissStatusAlert()
        check(restoreStore.saveFailure == nil && restoreStore.saveStatus == "", "恢复失败:点「×」之后警告清除")
        // 有没存上的草稿时:警告不能被这个入口清掉(横幅本来也不给「×」)
        let keepDir = dir.appendingPathComponent("keepalert", isDirectory: true)
        try! fm.createDirectory(at: keepDir, withIntermediateDirectories: true)
        let keepStore = NoteStore(directory: keepDir, defaults: MemoryDefaults())
        keepStore.showsSaveFailureAlert = false
        keepStore.createNote()
        keepStore.draft = "没存上的内容"
        try! fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: keepDir.path)
        _ = keepStore.saveNow(id: keepStore.selectedId!)
        try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: keepDir.path)
        keepStore.dismissStatusAlert()
        check(keepStore.saveFailure != nil && keepStore.canSaveDraftCopy, "保存失败:有没存上的草稿时,「知道了」不清警告")

        // select:没有待保存改动时,同步发现当前笔记被外部删除 → 保留同步选中的笔记,不按「保存改名」处理
        let selDir = dir.appendingPathComponent("select-sync", isDirectory: true)
        try! fm.createDirectory(at: selDir, withIntermediateDirectories: true)
        try! "甲\n".write(to: selDir.appendingPathComponent("甲.md"), atomically: true, encoding: .utf8)
        try! "乙\n".write(to: selDir.appendingPathComponent("乙.md"), atomically: true, encoding: .utf8)
        let selStore = NoteStore(directory: selDir, defaults: MemoryDefaults())
        selStore.select("甲")
        try! fm.removeItem(at: selDir.appendingPathComponent("甲.md"))
        selStore.select("甲")
        check(selStore.selectedId == "乙", "select:外部删除当前笔记后保留同步选中的笔记")

        // ⌘ 点击链接只打开网页、邮件和笔记目录里的附件
        func opened(_ target: String, file: String? = nil) -> String {
            openableLink(target, resolveRelative: { path in file.map { URL(fileURLWithPath: $0) } })?.absoluteString ?? "不打开"
        }
        check(opened("https://apple.com/a?b=1#c") == "https://apple.com/a?b=1#c" && opened("HTTP://Apple.com") == "HTTP://Apple.com"
              && opened("mailto:a@b.com") == "mailto:a@b.com", "链接:网页和邮件地址可以打开")
        check(opened("file:///Applications/Calculator.app") == "不打开" && opened("/Applications/Calculator.app") == "不打开"
              && opened("ssh://host") == "不打开" && opened("x-apple.systempreferences:com.apple.preference.security") == "不打开",
              "链接:本地文件、本地路径、自定义协议不打开")
        check(opened(".assets/手册.pdf", file: "/tmp/notes/.assets/手册.pdf") == "file:///tmp/notes/.assets/%E6%89%8B%E5%86%8C.pdf"
              && opened("不存在的附件.pdf", file: nil) == "不打开" && opened("a b") == "不打开",
              "链接:相对路径按笔记目录里的附件找,找不到就不打开")
        check(search(folded("1️⃣ 第一步"), contains: "1") && !folded("1️⃣ 第一步").contains("1"),
              "搜索:正文自带的组合字符里也搜得到键帽上的 1(有意的)")

        // 链接带标题是合法写法,要照常识别(原始字符串里的 "" 是一个双引号)
        func linkKinds(_ s: String) -> [String] {
            MarkdownParser.inline(s).map { if case .link(let u) = $0.kind { return "link(\(u))" } else { return "other" } }
        }
        let titledImage = MarkdownParser.line(#"![图](.assets/a.png "标题")"#, isTitle: false).kind
        check(linkKinds(#"[苹果](https://apple.com "标题")"#) == ["link(https://apple.com)"]
              && linkKinds("[苹果](https://apple.com '标题')") == ["link(https://apple.com)"]
              && linkKinds(#"[苹果](https://apple.com "他说\"好\"")"#) == ["link(https://apple.com)"]
              && titledImage == .image(alt: "图", path: ".assets/a.png"),
              "行内:带标题的链接和图片照常识别")
        // 带标题链接必须整体匹配(范围、链接文字、隐藏标记),不能靠裸链接识别器兜底
        let titledText = #"[苹果](https://apple.com "标题")"#
        let titledWhole = MarkdownParser.inline(titledText).first { if case .link = $0.kind { return true } else { return false } }
        check(titledWhole?.range == NSRange(location: 0, length: (titledText as NSString).length)
              && titledWhole?.textRange == NSRange(location: 1, length: 2),
              "行内:带标题链接整体匹配,链接文字范围正确(不再靠裸链接兜底)")
        let singleQuoted = "[a](b '单引号')"
        check(MarkdownParser.inline(singleQuoted).first?.range.length == (singleQuoted as NSString).length,
              "行内:单引号标题整体匹配")
        let escapedQuoted = #"[a](b "他说\"好\"")"#
        check(MarkdownParser.inline(escapedQuoted).first?.range.length == (escapedQuoted as NSString).length,
              "行内:转义双引号标题整体匹配")
        check(extractTags(from: "[#笔记](https://a.com \"标题\")").isEmpty
              && extractTags(from: "[#笔记](https://a.com)").isEmpty,
              "标签:带标题与不带标题的链接里的井号词都不算")

        // 混合围栏:``` 块里的 ~~~(及反过来)不是关闭符;关闭行不能带 info 串
        check(extractTags(from: "```\n#代码\n~~~\n#还是代码\n```\n#正文标签\n") == ["正文标签"],
              "围栏:``` 里的 ~~~ 不关闭代码块")
        check(extractTags(from: "~~~\n#代码\n```\n#还是代码\n~~~\n#正文\n") == ["正文"],
              "围栏:~~~ 里的 ``` 不关闭代码块")
        check(extractTags(from: "```\n#代码\n```js\n#仍是代码\n```\n#正文\n") == ["正文"],
              "围栏:带 info 的 ```js 不是关闭行")
        check(MarkdownParser.isFenceClose("```", of: ("`", 3)) && MarkdownParser.isFenceClose("````", of: ("`", 3))
              && !MarkdownParser.isFenceClose("```js", of: ("`", 3)) && !MarkdownParser.isFenceClose("~~~", of: ("`", 3))
              && !MarkdownParser.isFenceClose("```", of: ("`", 4)),
              "围栏:关闭行同字符、长度够、只跟空白")

        // 23) 外部原地覆盖写:目录监听收不到,靠后台定时比对修改时间和大小(2026-12)
        do {
            let pollDir = dir.appendingPathComponent("poll", isDirectory: true)
            try! fm.createDirectory(at: pollDir, withIntermediateDirectories: true)
            let aURL = pollDir.appendingPathComponent("甲.md"), bURL = pollDir.appendingPathComponent("乙.md")
            try! "甲的标题\n正文".write(to: aURL, atomically: true, encoding: .utf8)
            try! "乙的标题\n正文".write(to: bURL, atomically: true, encoding: .utf8)
            // 纯比对函数的检查另用一个实例:新建、删除文件会触动目录监听,它 250ms 后会排一次同步。
            // 下面测定时同步的实例要在这之后创建——到「停掉之后不再同步」那条检查为止,它的目录里
            // 只有原地覆盖写(目录监听收不到),那条检查才不依赖时序
            let probe = NoteStore(directory: pollDir, defaults: MemoryDefaults())
            func settle(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
            /// 等到条件成立(最多 limit 秒)再往下走。定时同步靠的是真实计时:只等固定时间的话,机器一慢
            /// (高负载、CI)要等的事还没发生就开查,偶发失败;等条件的话慢机器多等一会儿,结论不变
            func waitUntil(_ limit: TimeInterval, _ cond: () -> Bool) {
                let deadline = Date().addingTimeInterval(limit)
                while !cond() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            }
            // 原地覆盖写:同一个文件、不走临时文件,目录监听收不到。修改时间拨到 5 秒后,不依赖时间戳精度
            func overwriteInPlace(_ url: URL, _ text: String) {
                let handle = try! FileHandle(forWritingTo: url)
                try! handle.truncate(atOffset: 0)
                try! handle.write(contentsOf: Data(text.utf8))
                try? handle.close()
                try! fm.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: url.path)
            }

            let known = probe.knownFileMeta()
            check(known.count == 2 && NoteStore.diskDiffers(folder: pollDir, known: known) == false,
                  "定时比对:磁盘和上次读到的一样时不动")
            overwriteInPlace(bURL, "探针改的\n正文")
            check(NoteStore.diskDiffers(folder: pollDir, known: known) == true, "定时比对:原地覆盖写能发现")
            let cURL = pollDir.appendingPathComponent("丙.md")
            try! "新增".write(to: cURL, atomically: true, encoding: .utf8)
            check(NoteStore.diskDiffers(folder: pollDir, known: known) == true, "定时比对:外部新增能发现")
            try! fm.removeItem(at: cURL)
            try! fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: pollDir.path)
            let unreadable = NoteStore.diskDiffers(folder: pollDir, known: known)
            try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pollDir.path)
            check(unreadable == nil, "定时比对:目录读不出来返回 nil,不和「没有变化」混为一谈")

            let poll = NoteStore(directory: pollDir, defaults: MemoryDefaults())
            poll.showsSaveFailureAlert = false
            poll.changePollInterval = 0.05
            let title = { (id: String) in poll.notes.first { $0.id == id }?.title }
            _ = poll.select("甲")
            overwriteInPlace(bURL, "外部改过\n正文")   // 开着定时比对之前先改掉,看它开起来之后能不能发现

            poll.startChangePolling()
            poll.startChangePolling()   // 重复调用不会起第二个
            waitUntil(5) { title("乙") == "外部改过" }
            check(title("乙") == "外部改过" && poll.selectedId == "甲" && poll.draft == "甲的标题\n正文",
                  "定时同步:非当前笔记被原地覆盖写,几秒内刷进列表,当前笔记不受影响")
            overwriteInPlace(aURL, "甲被外部改了\n正文")
            waitUntil(5) { poll.draft == "甲被外部改了\n正文" }
            check(poll.draft == "甲被外部改了\n正文" && title("甲") == "甲被外部改了"
                  && poll.saveStatus.hasPrefix("已同步外部修改"),
                  "定时同步:当前笔记被原地覆盖写、本地没有未保存的改动时,编辑区跟着更新")
            poll.draft = "本地正在写的草稿"
            overwriteInPlace(aURL, "甲又被外部改了\n正文")
            settle(0.3)   // 这一条查的是「不该发生」:给定时比对留出几轮的时间,等不到也不算失败
            check(poll.draft == "本地正在写的草稿"
                  && (try? String(contentsOf: aURL, encoding: .utf8)) == "甲又被外部改了\n正文"
                  && !poll.flushPendingSave() && poll.canSaveDraftCopy,
                  "定时同步:本地有未保存的改动时不覆盖草稿,保存时照常拦住冲突")

            // 停掉(切到后台)之后不再同步。放在自己保存之前查:新建笔记、保存都会触动目录监听,
            // 它随后排的那次同步只能靠时间去等,会混进这条检查里。
            // 停掉那一刻还在读盘的比对不会再应用结果(实现里读完盘会再看一眼是否已停)
            poll.stopChangePolling()
            overwriteInPlace(bURL, "停掉之后改的\n正文")
            settle(0.4)   // 查的是「不该发生」:给定时比对留出几轮的时间,等不到也不算失败
            check(title("乙") == "外部改过", "定时同步:停掉(切到后台)之后不再同步")

            poll.startChangePolling()
            waitUntil(5) { title("乙") == "停掉之后改的" }
            poll.saveDraftCopy()
            _ = poll.select("甲")
            poll.draft = "自己改的\n正文"
            poll.scheduleSave()
            waitUntil(5) { (try? String(contentsOf: aURL, encoding: .utf8)) == "自己改的\n正文" }
            check((try? String(contentsOf: aURL, encoding: .utf8)) == "自己改的\n正文"
                  && NoteStore.diskDiffers(folder: pollDir, known: poll.knownFileMeta()) == false,
                  "定时比对:自己保存之后不把自己的写入当成外部修改(否则每 3 秒白同步一次)")

            let countBeforeLock = poll.notes.count
            try! fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: pollDir.path)
            waitUntil(5) { poll.folderError != nil }
            let errorWhileLocked = poll.folderError
            try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pollDir.path)
            waitUntil(5) { poll.folderError == nil }
            check((errorWhileLocked ?? "").hasPrefix("读取笔记目录失败") && poll.notes.count == countBeforeLock
                  && poll.folderError == nil,
                  "定时同步:目录中途读不了时说明原因、列表不清空,恢复后提示消失")
            poll.stopChangePolling()

            // 启动时目录就读不了(列表是空的):目录恢复后整体重读,并选中第一篇
            let blindPollDir = dir.appendingPathComponent("poll-blind", isDirectory: true)
            try! fm.createDirectory(at: blindPollDir, withIntermediateDirectories: true)
            try! "迟到的笔记\n正文".write(to: blindPollDir.appendingPathComponent("迟到.md"), atomically: true, encoding: .utf8)
            try! fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blindPollDir.path)
            let blindPoll = NoteStore(directory: blindPollDir, defaults: MemoryDefaults())
            let blindPollError = blindPoll.folderError
            try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: blindPollDir.path)
            blindPoll.changePollInterval = 0.05
            blindPoll.startChangePolling()
            waitUntil(5) { blindPoll.notes.map(\.id) == ["迟到"] }
            check(blindPollError != nil && blindPoll.notes.map(\.id) == ["迟到"] && blindPoll.selectedId == "迟到"
                  && blindPoll.draft == "迟到的笔记\n正文" && blindPoll.folderError == nil,
                  "定时同步:启动时目录读不了、列表是空的,目录恢复后整体重读并选中第一篇")
            blindPoll.stopChangePolling()
        }

        // 24) reloadNotes 保护未保存草稿与冲突基线(v0.3.5)
        do {
            let reloadDir = dir.appendingPathComponent("reload-protect", isDirectory: true)
            try! fm.createDirectory(at: reloadDir, withIntermediateDirectories: true)
            let aURL = reloadDir.appendingPathComponent("A.md"), bURL = reloadDir.appendingPathComponent("B.md")
            try! "笔记A\n旧内容".write(to: aURL, atomically: true, encoding: .utf8)
            try! "笔记B\n正文".write(to: bURL, atomically: true, encoding: .utf8)
            try! Data().write(to: reloadDir.appendingPathComponent(".seeded"))

            // 24a: 存在未保存草稿且保存失败时,期间当前笔记被外部删除 → reloadNotes 不应丢弃草稿或清除警告
            let s1 = NoteStore(directory: reloadDir, defaults: MemoryDefaults())
            s1.showsSaveFailureAlert = false
            _ = s1.select("A")
            s1.draft = "笔记A\n珍贵的未保存草稿"
            try! fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: reloadDir.path)
            try! fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: aURL.path)
            _ = s1.flushPendingSave()
            let hadFailure = s1.saveFailure != nil && s1.canSaveDraftCopy
            try! fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: reloadDir.path)
            try! fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: aURL.path)
            try! fm.removeItem(at: aURL)
            s1.reloadNotes()
            check(hadFailure && s1.selectedId == "A" && s1.draft == "笔记A\n珍贵的未保存草稿"
                  && s1.saveFailure != nil && s1.canSaveDraftCopy,
                  "重载保护:当前笔记被外部删除后重载,未保存草稿与保存失败警告保持不动")

            // 24b: 存在未保存草稿且期间当前笔记被外部修改 → reloadNotes 不应刷新冲突基线覆盖外部修改
            try! "笔记A\n旧内容".write(to: aURL, atomically: true, encoding: .utf8)
            let s2 = NoteStore(directory: reloadDir, defaults: MemoryDefaults())
            s2.showsSaveFailureAlert = false
            _ = s2.select("A")
            s2.draft = "笔记A\n本地未保存草稿"
            try! "笔记A\n外部新版本".write(to: aURL, atomically: true, encoding: .utf8)
            s2.reloadNotes()
            let saveBlocked = !s2.flushPendingSave()
            let diskAfter = try? String(contentsOf: aURL, encoding: .utf8)
            check(saveBlocked && diskAfter == "笔记A\n外部新版本" && s2.draft == "笔记A\n本地未保存草稿"
                  && s2.canSaveDraftCopy,
                  "重载保护:当前笔记被外部修改后重载,不绕过冲突检查覆盖外部内容")
        }

        // 25) 新建笔记首次保存改名不递增 editorSessionID(避免重建编辑器光标跳回行首)(v0.3.5)
        do {
            let sessDir = dir.appendingPathComponent("session-id", isDirectory: true)
            try! fm.createDirectory(at: sessDir, withIntermediateDirectories: true)
            try! "已有\n正文".write(to: sessDir.appendingPathComponent("已有.md"), atomically: true, encoding: .utf8)
            try! Data().write(to: sessDir.appendingPathComponent(".seeded"))
            let s = NoteStore(directory: sessDir, defaults: MemoryDefaults())
            s.showsSaveFailureAlert = false
            let beforeCreate = s.editorSessionID
            _ = s.createNote()
            let afterCreate = s.editorSessionID
            let initialId = s.selectedId
            s.draft = "周会记录\n第一条"
            let saved = s.flushPendingSave()
            let renamedId = s.selectedId
            let renamedFile = s.currentNote?.url.deletingPathExtension().lastPathComponent
            let afterRename = s.editorSessionID
            _ = s.select("已有")
            let afterSelect = s.editorSessionID
            check(afterCreate > beforeCreate && initialId != "已有" && saved
                  && renamedId == initialId && renamedFile == "周会记录"
                  && afterRename == afterCreate && afterSelect > afterRename,
                  "编辑器会话:新建和切笔记递增 editorSessionID,首次保存只改 file 不改 noteId")
        }

        // 26) syncExternalEdits 在当前笔记仅 mtime 变动时刷新 fileMetaCache,避免定时比对死循环(v0.3.5)
        do {
            let metaDir = dir.appendingPathComponent("meta-refresh", isDirectory: true)
            try! fm.createDirectory(at: metaDir, withIntermediateDirectories: true)
            let aURL = metaDir.appendingPathComponent("A.md")
            try! "标题\n相同正文".write(to: aURL, atomically: true, encoding: .utf8)
            try! Data().write(to: metaDir.appendingPathComponent(".seeded"))
            let s = NoteStore(directory: metaDir, defaults: MemoryDefaults())
            s.showsSaveFailureAlert = false
            _ = s.select("A")
            try! fm.setAttributes([.modificationDate: Date().addingTimeInterval(15)], ofItemAtPath: aURL.path)
            let before = NoteStore.diskDiffers(folder: metaDir, known: s.knownFileMeta())
            s.syncExternalEdits()
            let after = NoteStore.diskDiffers(folder: metaDir, known: s.knownFileMeta())
            check(before == true && after == false,
                  "外部同步:当前笔记仅时间戳变化时刷新元数据缓存,不再反复判定为有变化")
        }

        // 27) switchFolder 重启轮询并忽略旧目录在途比对(v0.3.5)
        do {
            let dirA = dir.appendingPathComponent("switch-a", isDirectory: true)
            let dirB = dir.appendingPathComponent("switch-b", isDirectory: true)
            try! fm.createDirectory(at: dirA, withIntermediateDirectories: true)
            try! fm.createDirectory(at: dirB, withIntermediateDirectories: true)
            try! "旧目录笔记".write(to: dirA.appendingPathComponent("旧.md"), atomically: true, encoding: .utf8)
            try! "新目录笔记".write(to: dirB.appendingPathComponent("新.md"), atomically: true, encoding: .utf8)
            try! Data().write(to: dirA.appendingPathComponent(".seeded"))
            try! Data().write(to: dirB.appendingPathComponent(".seeded"))
            let s = NoteStore(directory: dirA, defaults: MemoryDefaults())
            s.showsSaveFailureAlert = false
            s.changePollInterval = 0.05
            s.startChangePolling()
            let switched = s.switchFolder(to: dirB)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            s.stopChangePolling()
            check(switched && s.folder == dirB.standardizedFileURL && s.notes.map(\.id) == ["新"]
                  && s.selectedId == "新" && s.folderError == nil,
                  "切换目录:开启定时同步期间切目录,新目录状态不受旧目录干扰")
        }

        // 28) Shanji Vault v0/v1 双读与最小按需迁移（由 test.sh 在 macOS 执行）
        do {
            let vaultDir = dir.appendingPathComponent("vault-v0-v1", isDirectory: true)
            try! fm.createDirectory(at: vaultDir, withIntermediateDirectories: true)
            try! "旧标题\n旧正文".write(to: vaultDir.appendingPathComponent("旧笔记.md"), atomically: true, encoding: .utf8)
            try! "改名前旧正文".write(to: vaultDir.appendingPathComponent("未命名.md"), atomically: true, encoding: .utf8)
            try! Data("[\"旧笔记\",\"未命名\"]\n".utf8).write(to: vaultDir.appendingPathComponent(".pins.json"))
            try! Data().write(to: vaultDir.appendingPathComponent(".seeded"))
            let vaultDefaults = MemoryDefaults()
            let before = NoteStore(directory: vaultDir, defaults: vaultDefaults)
            before.showsSaveFailureAlert = false
            let manifestURL = vaultDir.appendingPathComponent(".shanji.json")
            check(!fm.fileExists(atPath: manifestURL.path)
                  && Set(before.notes.map(\.id)) == Set(["旧笔记", "未命名"]),
                  "Vault v0:无清单按文件名 stem 读取且启动不迁移")
            _ = before.select("未命名")
            let stableId = require(before.selectedId, "v0 未命名笔记 stableId")
            before.draft = "稳定标题\n改名后的正文"
            before.metadataWriteHandler = { data, url in
                if url.lastPathComponent == ".shanji.json" { throw NSError(domain: "test", code: 91) }
                try data.write(to: url, options: .atomic)
            }
            let injectedManifestFailure = before.saveNow(id: stableId)
            check(!injectedManifestFailure && before.selectedId == stableId
                  && before.saveStatus.hasPrefix("保存失败") && before.canSaveDraftCopy
                  && !fm.fileExists(atPath: manifestURL.path)
                  && !fm.fileExists(atPath: vaultDir.appendingPathComponent("稳定标题.md").path)
                  && (try? String(contentsOf: vaultDir.appendingPathComponent("未命名.md"), encoding: .utf8)) == "改名前旧正文",
                  "Vault 原子写:清单失败不报告成功，并回滚正文与文件移动")
            before.metadataWriteHandler = nil
            check(before.saveNow(id: stableId) && before.selectedId == stableId
                  && before.currentNote?.url.lastPathComponent == "稳定标题.md"
                  && before.historyEntries(id: stableId).map(\.content) == ["改名前旧正文"]
                  && before.isPinned(stableId)
                  && vaultDefaults.string(forKey: "shanji.lastSelected") == stableId,
                  "Vault 迁移:应用内改名只更新 file，ID、历史与 lastSelected 不变")

            var root = try! JSONSerialization.jsonObject(with: try! Data(contentsOf: manifestURL)) as! [String: Any]
            var entries = root["notes"] as! [String: Any]
            let stableEntry = entries[stableId] as! [String: Any]
            let legacyEntry = entries["旧笔记"] as! [String: Any]
            check(root["schemaVersion"] as? Int == 1 && stableEntry["file"] as? String == "稳定标题.md"
                  && stableEntry["createdAt"] is NSNull && legacyEntry["createdAt"] is NSNull,
                  "Vault 迁移:按需原子生成 v1，未知创建时间写 null")

            before.metadataWriteHandler = { data, url in
                if url.lastPathComponent == ".pins.json" { throw NSError(domain: "test", code: 92) }
                try data.write(to: url, options: .atomic)
            }
            before.togglePin(stableId)
            check(before.isPinned(stableId) && before.saveStatus.hasPrefix("置顶保存失败"),
                  "Vault 原子写:置顶失败不报告成功，并恢复内存 pin 状态")
            before.metadataWriteHandler = nil

            // 另一平台的合法记录和未识别字段在 macOS 后续清单写回中必须保留。
            root["futureHint"] = "preserve me"
            entries["hap-legacy"] = ["file": "鸿蒙正文.txt", "createdAt": NSNull(), "custom": 42]
            root["notes"] = entries
            try! JSONSerialization.data(withJSONObject: root).write(to: manifestURL, options: .atomic)
            try! "外部恢复\n正文".write(to: vaultDir.appendingPathComponent("未登记.md"), atomically: true, encoding: .utf8)
            let after = NoteStore(directory: vaultDir, defaults: vaultDefaults)
            after.showsSaveFailureAlert = false
            check(after.selectedId == stableId && after.currentNote?.url.lastPathComponent == "稳定标题.md"
                  && after.isPinned("旧笔记") && after.isPinned(stableId)
                  && after.notes.contains { $0.id == "未登记" },
                  "Vault v1:重启按 ID 恢复 file、lastSelected、pins，并扫描未登记正文")
            _ = after.select("旧笔记")
            after.draft = "旧标题\n触发清单写回"
            check(after.saveNow(id: "旧笔记"), "Vault v1:正文保存成功")
            let rewritten = try! JSONSerialization.jsonObject(with: try! Data(contentsOf: manifestURL)) as! [String: Any]
            let rewrittenEntries = rewritten["notes"] as! [String: Any]
            let hapEntry = rewrittenEntries["hap-legacy"] as! [String: Any]
            check(rewritten["futureHint"] as? String == "preserve me"
                  && hapEntry["file"] as? String == "鸿蒙正文.txt" && hapEntry["custom"] as? Int == 42
                  && rewrittenEntries[stableId] != nil && rewrittenEntries["未登记"] != nil,
                  "Vault v1:macOS 写回保留 HAP 记录、未知字段和恢复条目")

            let futureDir = dir.appendingPathComponent("vault-future", isDirectory: true)
            try! fm.createDirectory(at: futureDir, withIntermediateDirectories: true)
            let bodyURL = futureDir.appendingPathComponent("仍有正文.md")
            try! "不得覆盖".write(to: bodyURL, atomically: true, encoding: .utf8)
            let futureManifest = futureDir.appendingPathComponent(".shanji.json")
            let futureBytes = Data("{\"schemaVersion\":2,\"notes\":{}}\n".utf8)
            try! futureBytes.write(to: futureManifest)
            let future = NoteStore(directory: futureDir, defaults: MemoryDefaults())
            future.showsSaveFailureAlert = false
            check(future.notes.isEmpty && !future.createNote()
                  && (try? Data(contentsOf: futureManifest)) == futureBytes
                  && (try? String(contentsOf: bodyURL, encoding: .utf8)) == "不得覆盖",
                  "Vault:高版本清单不按 v0 打开或覆盖")

            let booleanManifest = Data("{\"schemaVersion\":true,\"notes\":{}}\n".utf8)
            check((try? VaultManifest(data: booleanManifest)) == nil,
                  "Vault:JSON true 不会按数字 1 接受")
            let numericManifest = Data("{\"schemaVersion\":1,\"notes\":{}}\n".utf8)
            check((try? VaultManifest(data: numericManifest)) != nil,
                  "Vault:NSNumber 数字 1 不会被误判为 Bool")

            var conflict = try! VaultManifest(data: nil)
            _ = try! conflict.locate(files: [
                vaultDir.appendingPathComponent("冲突.md"), vaultDir.appendingPathComponent("冲突.txt"),
            ], generator: { "另配稳定ID" })
            let conflictJSON = try! JSONSerialization.jsonObject(with: try! conflict.serialized()) as! [String: Any]
            let conflictNotes = conflictJSON["notes"] as! [String: Any]
            check((conflictNotes["冲突"] as! [String: Any])["file"] as? String == "冲突.md"
                  && (conflictNotes["另配稳定ID"] as! [String: Any])["file"] as? String == "冲突.txt",
                  "Vault:v0 legacy ID 冲突保留两个文件记录")
        }

        // 同步计划的纯逻辑测试在 SyncEngineTests.swift 里
        syncPlannerTests(check: check, log: log)
        syncCoordinatorTests(check: check, log: log)
        syncControllerTests(check: check, log: log)

        if failures.isEmpty {
            print("✅ 全部 \(passed) 项测试通过")
        } else {
            print("❌ \(failures.count) 项失败:")
            for f in failures { print("   - \(f)") }
            failExit()
        }
    }

    /// 编辑器行为:回车续行、勾选框、加粗开关、标记显隐、上下键、撤销、增量重排。
    /// 用离屏窗口 + 程序构造的按键事件,不点真实界面
    @MainActor
    static func runEditorBehaviorTests(check: (Bool, String, () -> String) -> Void) {
        func key(_ code: UInt16, _ chars: String, flags: NSEvent.ModifierFlags = [], win: Int = 1) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: win, context: nil,
                             characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
        }
        func esc(_ s: String) -> String { s.replacingOccurrences(of: "\n", with: "⏎") }
        final class Box { var text = ""; var focus = false }

        let defaults = MemoryDefaults()
        let c = NoteEditorController(settings: EditorSettings(defaults: defaults))
        let win = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 640, height: 500), styleMask: [.borderless],
                           backing: .buffered, defer: false)
        c.scrollView.frame = NSRect(x: 0, y: 0, width: 640, height: 500)
        win.contentView = c.scrollView
        win.orderBack(nil)
        let box = Box()
        let text = Binding<String>(get: { box.text }, set: { box.text = $0 })
        let focus = Binding<Bool>(get: { box.focus }, set: { box.focus = $0 })
        let tv = c.textView, lm = tv.layoutManager!, tc = tv.textContainer!, st = tv.textStorage!
        let enter = key(36, "\r", win: win.windowNumber)
        let down = key(125, "\u{F701}", win: win.windowNumber), up = key(126, "\u{F700}", win: win.windowNumber)
        /// 显隐更新是延后到本轮事件之后的:等它落地。等到它真的做完,而不是只等固定的 20ms——
        /// 机器一慢(高负载、CI)更新还没落地就开比,属性和整篇重排对不上,偶发失败
        func settle() {
            let deadline = Date().addingTimeInterval(5)
            while c.revealScheduled, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        func load(_ s: String, caret: Int? = nil) {
            box.text = s
            c.update(text: text, isFocused: focus, isEnabled: true, placeholder: "")
            _ = win.makeFirstResponder(tv)
            tv.setSelectedRange(NSRange(location: caret ?? (s as NSString).length, length: 0))
            settle()
            lm.ensureLayout(for: tc)
        }
        func isHidden(_ i: Int) -> Bool { (st.attribute(.font, at: i, effectiveRange: nil) as! NSFont).pointSize < 1 }
        func font(_ i: Int) -> NSFont { st.attribute(.font, at: i, effectiveRange: nil) as! NSFont }
        func caret() -> Int { tv.selectedRange().location }
        /// 回车之后:文本等于 want,光标在末尾
        func enterCheck(_ want: String, _ name: String) {
            tv.keyDown(with: enter)
            check(box.text == want && tv.selectedRange() == NSRange(location: (want as NSString).length, length: 0), name,
                  { "「\(esc(box.text))」光标 \(caret())(期望 \(want.count))" })
        }
        func ns(_ s: String) -> NSString { s as NSString }

        // 回车续行
        load("- 买牛奶")
        enterCheck("- 买牛奶\n- ", "编辑器:无序列表回车续上「- 」")
        tv.insertText("面包", replacementRange: tv.selectedRange())
        check(box.text == "- 买牛奶\n- 面包", "编辑器:续行后接着输入", { esc(box.text) })
        enterCheck("- 买牛奶\n- 面包\n- ", "编辑器:再回车继续下一项")
        enterCheck("- 买牛奶\n- 面包\n", "编辑器:空项回车收掉这一项,结束列表")
        load("1. 第一")
        enterCheck("1. 第一\n2. ", "编辑器:有序列表回车续「2. 」")
        enterCheck("1. 第一\n", "编辑器:有序空项回车结束列表")
        load("9. 第九")
        enterCheck("9. 第九\n10. ", "编辑器:有序列表序号进位")
        load("3) 括号序号")
        enterCheck("3) 括号序号\n4) ", "编辑器:有序列表沿用原来的分隔符")
        load("- [x] 已完成")
        enterCheck("- [x] 已完成\n- [ ] ", "编辑器:清单新的一项默认未勾选")
        load("+ 加号列表")
        enterCheck("+ 加号列表\n+ ", "编辑器:无序列表沿用原来的符号")
        load("  - 缩进项")
        enterCheck("  - 缩进项\n  - ", "编辑器:嵌套列表续行保留缩进")
        load("> 引用")
        enterCheck("> 引用\n> ", "编辑器:引用回车续「> 」")
        enterCheck("> 引用\n", "编辑器:空引用回车结束引用")
        load("普通一行")
        enterCheck("普通一行\n", "编辑器:普通段落回车就是换行")
        load("- 买牛奶", caret: 1)
        tv.keyDown(with: enter)
        check(box.text == "-\n 买牛奶" && caret() == 2, "编辑器:光标在标记里不续行,原样换行", { esc(box.text) })
        load("- 第一项第二项", caret: 5)
        tv.keyDown(with: enter)
        check(box.text == "- 第一项\n- 第二项" && caret() == 8, "编辑器:光标在项中间拆成两项", { esc(box.text) })

        // 勾选框
        load("- [ ] 买牛奶")
        let box0 = c.styler.checkboxRect(forLine: 0, lm: lm)!
        let p = tv.convert(NSPoint(x: box0.midX + tv.textContainerOrigin.x, y: box0.midY + tv.textContainerOrigin.y), to: nil)
        let click = NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: 0, windowNumber: win.windowNumber,
                                       context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        tv.setSelectedRange(NSRange(location: 8, length: 0))
        settle()
        tv.mouseDown(with: click)
        check(box.text == "- [x] 买牛奶" && caret() == 8, "编辑器:点勾选框勾上,光标不动", { esc(box.text) })
        tv.mouseDown(with: click)
        check(box.text == "- [ ] 买牛奶", "编辑器:再点一下取消勾选", { esc(box.text) })

        // 加粗 / 斜体 / 删除线 / 行内代码
        load("这是重点内容")
        tv.setSelectedRange(NSRange(location: 2, length: 2))
        settle()
        tv.toggleEmphasis("**")
        check(box.text == "这是**重点**内容" && tv.selectedRange() == NSRange(location: 4, length: 2), "编辑器:⌘B 选区包上 **", { esc(box.text) })
        tv.toggleEmphasis("**")
        check(box.text == "这是重点内容" && tv.selectedRange() == NSRange(location: 2, length: 2), "编辑器:再按 ⌘B 去掉 **", { esc(box.text) })
        tv.toggleEmphasis("*")
        tv.toggleEmphasis("~~")
        tv.toggleEmphasis("`")
        check(box.text == "这是*~~`重点`~~*内容", "编辑器:斜体/删除线/代码可以叠加", { esc(box.text) })
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        settle()
        tv.toggleEmphasis("**")
        check(box.text == "****这是*~~`重点`~~*内容" && caret() == 2, "编辑器:没有选区时插入一对,光标在中间", { esc(box.text) })
        load("**粗体**")
        tv.setSelectedRange(NSRange(location: 0, length: 6))
        settle()
        tv.toggleEmphasis("**")
        check(box.text == "粗体" && tv.selectedRange() == NSRange(location: 0, length: 2), "编辑器:选区自带标记时去掉", { esc(box.text) })
        load("abc def")
        tv.setSelectedRange(NSRange(location: 0, length: 3))
        settle()
        _ = tv.performKeyEquivalent(with: key(11, "b", flags: .command))
        tv.setSelectedRange(NSRange(location: 8, length: 3))
        settle()
        _ = tv.performKeyEquivalent(with: key(34, "i", flags: .command))
        _ = tv.performKeyEquivalent(with: key(7, "X", flags: [.command, .shift]))
        _ = tv.performKeyEquivalent(with: key(14, "e", flags: .command))
        check(box.text == "**abc** *~~`def`~~*", "编辑器:⌘B / ⌘I / ⇧⌘X / ⌘E 键盘事件", { esc(box.text) })

        // 标记显隐
        var doc = "- [ ] 买牛奶\n- 第二项"
        load(doc)
        let second = ns(doc).range(of: "- 第二项").location
        check(isHidden(0) && isHidden(5) && !isHidden(6), "编辑器:光标不在时前缀收起,正文正常", { "" })
        tv.setSelectedRange(NSRange(location: 2, length: 0))
        settle()
        check(!isHidden(0) && c.styler.lines[0].revealed, "编辑器:光标进到前缀里显示原文", { "" })
        tv.setSelectedRange(NSRange(location: 6, length: 0))
        settle()
        check(isHidden(0) && isHidden(second) && !isHidden(second + 2), "编辑器:光标回到正文重新收起", { "" })
        tv.setSelectedRange(NSRange(location: 7, length: 3))
        settle()
        check(isHidden(0), "编辑器:选区不碰前缀保持收起", { "" })
        tv.setSelectedRange(NSRange(location: 1, length: 8))
        settle()
        check(!isHidden(0), "编辑器:选区压到前缀时显示", { "" })
        tv.setSelectedRange(NSRange(location: second + 3, length: 0))
        settle()
        check(isHidden(0), "编辑器:选区离开后收起", { "" })
        doc = "看 [苹果](https://apple.com) 尾"
        load(doc)
        let bracket = ns(doc).range(of: "](").location, tail = ns(doc).range(of: " 尾").location
        check(isHidden(bracket) && isHidden(tail - 1) && !isHidden(bracket - 1) && !isHidden(tail), "编辑器:链接地址收起,链接文字正常", { "" })
        check(c.styler.link(at: 3)?.absoluteString == "https://apple.com", "编辑器:⌘点击可取到链接地址", { "" })
        doc = "---\n分隔线上下"
        load(doc)
        check(isHidden(0) && isHidden(2) && !isHidden(5), "编辑器:分隔线整行收起", { "" })
        tv.setSelectedRange(NSRange(location: 1, length: 0))
        settle()
        check(!isHidden(1), "编辑器:光标进到分隔线显示原文", { "" })

        // 上下键
        doc = "a\n- [ ] 买牛奶\n- 第二项"
        load(doc, caret: 1)
        tv.keyDown(with: down)
        check(caret() == ns(doc).range(of: "买牛奶").location && isHidden(2), "编辑器:从短行按↓落到正文开头,不闪出标记",
              { "光标 \(caret())" })
        tv.keyDown(with: up)
        check(caret() == 1, "编辑器:再按↑回到上一行", { "光标 \(caret())" })
        tv.keyDown(with: down)
        tv.keyDown(with: down)
        check(caret() == ns(doc).range(of: "第二项").location, "编辑器:连按↓↓沿着各项正文走", { "光标 \(caret())" })
        doc = "x\n- [ ] 买牛奶\ny"
        load(doc, caret: 2)
        check(!isHidden(2), "编辑器:光标停在清单行首时标记显示着", { "" })
        tv.keyDown(with: down)
        settle()
        check(caret() == 13 && isHidden(2), "编辑器:从清单行首按↓,下一行落点正确且原行标记重新收起",
              { "光标 \(caret()) 隐藏=\(isHidden(2))" })

        // 外部替换与撤销
        load("第一行")
        tv.insertText("再加一行\n", replacementRange: tv.selectedRange())
        check(box.text == "第一行再加一行\n" && caret() == 8, "编辑器:输入后绑定拿到新文本", { esc(box.text) })
        box.text = "换了一篇"
        c.update(text: text, isFocused: focus, isEnabled: true, placeholder: "")
        check(tv.string == "换了一篇" && c.styler.lines.count == 1 && caret() == 4, "编辑器:外部替换整体换掉,光标夹到范围内", { "" })

        // 增量重排
        doc = "```\ncode\n```\n之后的正文\n更多"
        load(doc)
        check(isHidden(0) && isHidden(2) && isHidden(10) && !isHidden(5) && !isHidden(13), "编辑器:光标不在代码块里,围栏收起", { "" })
        tv.setSelectedRange(NSRange(location: 6, length: 0))
        settle()
        check(!isHidden(0) && !isHidden(10), "编辑器:光标进到代码块里,围栏显示", { "" })
        tv.setSelectedRange(NSRange(location: 3, length: 0))
        settle()
        check(!isHidden(0) && !isHidden(10), "编辑器:光标在围栏行上,围栏显示", { "" })
        tv.setSelectedRange(NSRange(location: 14, length: 0))
        settle()
        check(isHidden(0) && isHidden(10), "编辑器:光标离开代码块,围栏重新收起", { "" })
        let bodyFont = font(ns(doc).range(of: "之后").location)
        check(font(5).fontName != bodyFont.fontName, "编辑器:代码块用等宽字体", { "" })
        tv.setSelectedRange(NSRange(location: 4, length: 0))
        settle()
        tv.insertText("x", replacementRange: tv.selectedRange())
        check(c.styler.lines.count == 5 && font(ns(tv.string).range(of: "之后").location) == bodyFont
              && font(5).fontName != bodyFont.fontName, "编辑器:代码块内改动,各行样式各归各位", { "行数 \(c.styler.lines.count)" })
        tv.insertText("\n", replacementRange: tv.selectedRange())
        check(c.styler.lines.count == 6 && font(ns(tv.string).range(of: "之后").location) == bodyFont, "编辑器:插入换行后行表跟着变",
              { "行数 \(c.styler.lines.count)" })
        load("标题\n正文一\n正文二")
        let titleFont = font(0)
        check(titleFont.pointSize > bodyFont.pointSize && font(3) == bodyFont, "编辑器:首行是标题,其余是正文", { "" })
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        settle()
        tv.insertText("新\n", replacementRange: tv.selectedRange())
        check(font(0) == titleFont && font(2) == bodyFont, "编辑器:最前面插入新行,新行成标题、老标题降级", { "" })
        doc = "```\ncode\n```\n正文"
        load(doc)
        tv.setSelectedRange(NSRange(location: 10, length: 4))
        settle()
        tv.insertText("", replacementRange: tv.selectedRange())
        check(c.styler.lines[1].style.kind == .code && c.styler.lines[2].style.kind == .code, "编辑器:删掉闭合围栏,后面的正文并入代码块",
              { "\(c.styler.lines.map { $0.style.kind })" })
        tv.undoManager?.undo()
        check(tv.string == doc && c.styler.lines[2].style.kind == .codeFence, "编辑器:撤销后围栏回来,各行样式复原",
              { "\(c.styler.lines.map { $0.style.kind })" })

        // 中文字形:显式换成苹方后宽度正常(曾经出现过汉字被排成零宽)
        load("周会记录 #工作\n第二行")
        let glyph = { (i: Int) in lm.location(forGlyphAt: lm.glyphIndexForCharacter(at: i)).x }
        check(glyph(1) - glyph(0) > 20 && font(0).fontName.contains("PingFang"), "编辑器:汉字用苹方,宽度正常", { font(0).fontName })

        // 大写 [X] 勾选框点击一次即取消勾选
        load("- [X] 大写勾选", caret: 8)
        if let rect = c.styler.checkboxRect(forLine: 0, lm: lm) {
            let p = tv.convert(NSPoint(x: rect.midX + tv.textContainerOrigin.x, y: rect.midY + tv.textContainerOrigin.y), to: nil)
            tv.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: 0,
                                                  windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
            check(tv.string == "- [ ] 大写勾选", "编辑器:大写 [X] 勾选框点一下取消勾选", { esc(tv.string) })
        }

        // 外观/主题切换同步刷新光标色与选区色
        c.settings.themeID = "clean"
        win.appearance = NSAppearance(named: .aqua)
        c.update(text: text, isFocused: focus, isEnabled: true, placeholder: "")
        let lightCaret = tv.insertionPointColor
        win.appearance = NSAppearance(named: .darkAqua)
        c.update(text: text, isFocused: focus, isEnabled: true, placeholder: "")
        let darkCaret = tv.insertionPointColor
        check(lightCaret != darkCaret && darkCaret == c.styler.colors.accent,
              "编辑器:深浅色切换同步刷新光标强调色", { "\(String(describing: lightCaret)) vs \(String(describing: darkCaret))" })
        win.appearance = nil

        // 光标落入隐藏标记时 typingAttributes 不继承 0.1pt 透明字体
        load("- [ ] 清单正文", caret: 8)
        tv.setSelectedRange(NSRange(location: 1, length: 0))
        let typingFont = tv.typingAttributes[.font] as? NSFont
        let typingColor = tv.typingAttributes[.foregroundColor] as? NSColor
        check((typingFont?.pointSize ?? 0) > 5 && typingColor != .clear,
              "编辑器:光标落入隐藏标记时 typingAttributes 不变透明极小字",
              { "font=\(String(describing: typingFont?.pointSize)) color=\(String(describing: typingColor))" })

        // 编辑器内查找与循环跳转
        load("苹果 香蕉 苹果", caret: 0)
        let hit1 = c.findNext("苹果", fromStart: true)
        let r1 = tv.selectedRange()
        let hit2 = c.findNext("苹果")
        let r2 = tv.selectedRange()
        let hit3 = c.findNext("苹果")
        let r3 = tv.selectedRange()
        check(hit1 && hit2 && hit3 && r1.location == 0 && r2.location == 6 && r3.location == 0,
              "编辑器:页内查找定位与循环跳转", { "r1=\(r1) r2=\(r2) r3=\(r3)" })

        // Live Preview:行内标记默认收起,光标移入才显形;链接不残留孤立 [
        doc = "看 **重点** 和 [苹果](https://apple.com) #工作"
        load(doc, caret: 0)
        let boldStart = ns(doc).range(of: "**重点**").location
        let linkOpen = ns(doc).range(of: "[").location
        let tagPos = ns(doc).range(of: "#工作").location
        check(isHidden(boldStart) && isHidden(boldStart + 4) && !isHidden(boldStart + 2)
              && isHidden(linkOpen), "编辑器:行内加粗与链接左括号在非聚焦态收起", { "" })
        tv.setSelectedRange(NSRange(location: boldStart + 2, length: 0))
        settle()
        check(!isHidden(boldStart) && !isHidden(boldStart + 4) && isHidden(linkOpen),
              "编辑器:光标进入行内加粗时只展开该处标记", { "" })
        check(c.styler.tag(at: tagPos) == "工作", "编辑器:正文标签可被 ⌘ 点击识别", { String(describing: c.styler.tag(at: tagPos)) })

        // 标记被改掉之后,行内样式要跟着清干净(不能只看段首一个字上有哪些旧属性)
        func has(_ key: NSAttributedString.Key, _ text: String) -> String {
            (0..<(text as NSString).length).map { st.attribute(key, at: $0, effectiveRange: nil) == nil ? "." : "X" }.joined()
        }
        load("a ~~del~~ b", caret: 9)
        tv.replaceCharacters(in: NSRange(location: 7, length: 2), with: "")
        settle()
        check(tv.string == "a ~~del b" && has(.strikethroughStyle, tv.string) == ".........", "编辑器:去掉闭合的 ~~ 之后删除线跟着消失", { has(.strikethroughStyle, tv.string) })
        load("a #工作 b", caret: 3)
        tv.insertText(" ", replacementRange: tv.selectedRange())
        settle()
        check(tv.string == "a # 工作 b" && has(.noteTag, tv.string) == "........", "编辑器:标签被拆开之后不再是标签", { has(.noteTag, tv.string) })
        load("a `code` b", caret: 2)
        tv.replaceCharacters(in: NSRange(location: 2, length: 1), with: "")
        settle()
        check(tv.string == "a code` b" && has(.noteCode, tv.string) == ".........", "编辑器:去掉起始反引号之后不再是行内代码", { has(.noteCode, tv.string) })
        load("a [字](https://q.com) b", caret: 5)
        tv.replaceCharacters(in: NSRange(location: 5, length: 15), with: "")
        settle()
        check(tv.string == "a [字] b" && has(.noteLink, tv.string) == "......." && c.styler.link(at: 3) == nil, "编辑器:链接语法残缺之后 ⌘ 点击不再当链接",
              { has(.noteLink, tv.string) })

        // 已勾选待办柔和删除线 + ⇧⌘L 切换清单
        load("- [x] 已完成事项", caret: 8)
        let strikeVal = tv.textStorage!.attribute(.strikethroughStyle, at: 7, effectiveRange: nil) as? Int
        check(strikeVal == NSUnderlineStyle.single.rawValue, "编辑器:已勾选待办项正文带删除线", { String(describing: strikeVal) })
        load("普通待办", caret: 2)
        tv.toggleChecklist()
        let step1 = tv.string
        tv.toggleChecklist()
        let step2 = tv.string
        tv.toggleChecklist()
        let step3 = tv.string
        check(step1 == "- [ ] 普通待办" && step2 == "- [x] 普通待办" && step3 == "普通待办",
              "编辑器:⇧⌘L 在普通/未勾/已勾间循环切换", { "\(step1) | \(step2) | \(step3)" })

        // 关闭自动安全区插值,避免首行标题被滚出视口
        check(!c.scrollView.automaticallyAdjustsContentInsets, "编辑器:关闭滚动视图自动安全区插值", { "" })

        // 长段落打字:样式按段跳过没变的部分、很长的行里裸链接放到后台识别。
        // 守两条:各种改动之后,文本上的属性和「整篇从头重排」逐字符一样;长行最终拿到的链接和当场识别一样
        let managed: [NSAttributedString.Key] = [.font, .foregroundColor, .underlineStyle, .underlineColor, .strikethroughStyle,
                                                 .paragraphStyle, .noteLink, .noteCode, .noteTag]
        func sameAsFresh(_ name: String) {
            settle()   // 光标显隐的更新延后到本轮事件之后,等它落地再比
            let n = st.length
            // 0.1 号的隐藏字体,TextKit 会按字符合不适合回退成别的字体,字体名不要求一致
            func sameFont(_ x: Any, _ y: Any?) -> Bool {
                guard let a = x as? NSFont, let b = y as? NSFont else { return (x as AnyObject).isEqual(y) }
                if a.pointSize < 1 && b.pointSize < 1 { return true }
                return a.isEqual(b)
            }
            let before = (0..<n).map { i -> [NSAttributedString.Key: Any] in
                var d: [NSAttributedString.Key: Any] = [:]
                for k in managed where st.attribute(k, at: i, effectiveRange: nil) != nil { d[k] = st.attribute(k, at: i, effectiveRange: nil)! }
                return d
            }
            c.styler.restyleAll()
            var diff = -1
            if st.length == n {
                outer: for i in 0..<n {
                    for k in managed {
                        switch (before[i][k], st.attribute(k, at: i, effectiveRange: nil)) {
                        case (nil, nil): continue
                        case (let x?, let y?): if k == .font ? !sameFont(x, y) : !(x as AnyObject).isEqual(y) { diff = i }
                        default: diff = i
                        }
                        if diff >= 0 { break outer }
                        _ = k
                    }
                }
            }
            check(diff < 0, name, { "第 \(diff) 个字符的属性与整篇重排不一致" })
        }
        func waitLinkScan() {
            for _ in 0..<400 where c.styler.lines.contains(where: { $0.linksPending }) {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
        }
        let longPara = String(repeating: "中文段落里夹着 **加粗** 和 `代码` 以及 [链接](https://example.com)，", count: 12)
        doc = "标题\n" + longPara + "\n- [ ] 待办 **粗** `码` #标签\n> 引用 https://example.com/x 尾\n```js\nx < 1\n```\n"
        load(doc)
        sameAsFresh("编辑器:打开后的属性与整篇重排一致")
        let paraStart = 3, paraEnd = paraStart + (longPara as NSString).length
        // 段尾打一个字:只重写变了的最后一两段,不是整段
        tv.setSelectedRange(NSRange(location: paraEnd, length: 0))
        let writesBefore = c.styler.writes
        tv.insertText("性", replacementRange: tv.selectedRange())
        check(c.styler.writes - writesBefore <= 3, "编辑器:长段落里打一个字只重写末尾的样式段", { "写了 \(c.styler.writes - writesBefore) 段" })
        sameAsFresh("编辑器:段尾打字后属性与整篇重排一致")
        // 加粗中间插字
        let boldAt = paraStart + (longPara as NSString).range(of: "加粗").location + 1
        tv.setSelectedRange(NSRange(location: boldAt, length: 0))
        tv.insertText("真", replacementRange: tv.selectedRange())
        sameAsFresh("编辑器:加粗中间插字后属性与整篇重排一致")
        // 删掉跨样式的几个字符
        tv.replaceCharacters(in: NSRange(location: paraStart + 9, length: 6), with: "")
        sameAsFresh("编辑器:跨样式删除后属性与整篇重排一致")
        // 段落中间回车拆成两行,再删掉换行并回去
        tv.replaceCharacters(in: NSRange(location: paraStart + 40, length: 0), with: "\n")
        sameAsFresh("编辑器:拆行后属性与整篇重排一致")
        tv.replaceCharacters(in: NSRange(location: paraStart + 40, length: 1), with: "")
        sameAsFresh("编辑器:并行后属性与整篇重排一致")
        // 像粘贴一样换掉一段带各种标记的文字
        tv.replaceCharacters(in: NSRange(location: paraStart + 30, length: 50), with: "新 **内容** `码` [址](https://b.com/p) #新标签 ~~删~~")
        sameAsFresh("编辑器:整段替换后属性与整篇重排一致")
        // 撤销
        tv.undoManager?.undo()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        sameAsFresh("编辑器:撤销后属性与整篇重排一致")
        // 光标进出行内标记、清单前缀
        let marks = ns(tv.string).range(of: "**真加粗**")
        tv.setSelectedRange(NSRange(location: marks.location, length: 0))
        settle()
        sameAsFresh("编辑器:光标进入加粗标记后属性与整篇重排一致")
        tv.setSelectedRange(NSRange(location: 0, length: 0))
        settle()
        sameAsFresh("编辑器:光标离开后属性与整篇重排一致")
        // 换字号:之前写的样式段全部作废
        c.settings.fontSize = 18
        c.update(text: text, isFocused: focus, isEnabled: true, placeholder: "")
        tv.insertText("字", replacementRange: tv.selectedRange())
        sameAsFresh("编辑器:换字号后打字,属性与整篇重排一致")
        c.settings.fontSize = 16
        c.update(text: text, isFocused: focus, isEnabled: true, placeholder: "")

        // 很长的行里的裸链接
        let filler = String(repeating: "很长的一段话，", count: 420)       // 2940 个单元,超过 linkSyncLimit
        doc = filler + "见 https://example.com/a 然后 " + filler
        load(doc)
        let firstURL = ns(doc).range(of: "https://example.com/a")
        check(c.styler.link(at: firstURL.location + 2)?.absoluteString == "https://example.com/a" && !c.styler.lines[0].linksPending,
              "编辑器:很长的行打开时裸链接当场识别", { "" })
        tv.insertText("尾", replacementRange: tv.selectedRange())
        check(c.styler.lines[0].linksPending && c.styler.link(at: firstURL.location + 2)?.absoluteString == "https://example.com/a",
              "编辑器:长行里打字不重新识别,离得远的裸链接先沿用着", { "" })
        tv.insertText(" https://new.example.org/x", replacementRange: tv.selectedRange())
        let newURL = ns(tv.string).range(of: "https://new.example.org/x")
        check(c.styler.lines[0].linksPending && c.styler.link(at: newURL.location + 2) == nil, "编辑器:长行里新打出来的链接等后台识别", { "" })
        c.styler.scanPendingLinks()
        waitLinkScan()
        check(!c.styler.lines[0].linksPending && c.styler.link(at: newURL.location + 2)?.absoluteString == "https://new.example.org/x"
              && c.styler.link(at: firstURL.location + 2)?.absoluteString == "https://example.com/a",
              "编辑器:后台识别完,新旧链接都在", { String(describing: c.styler.lines[0].links.map(\.url)) })
        sameAsFresh("编辑器:后台识别补上链接后属性与整篇重排一致")
        // 紧贴着链接打字:这个链接可能被拉长,先收起,核对完再按整行识别的结果显示
        tv.setSelectedRange(NSRange(location: NSMaxRange(firstURL), length: 0))
        tv.insertText("字", replacementRange: tv.selectedRange())
        check(c.styler.lines[0].linksPending && c.styler.link(at: firstURL.location + 2) == nil, "编辑器:紧贴裸链接打字,先收起等核对",
              { "待核对 \(c.styler.lines[0].linksPending)，链接 \(String(describing: c.styler.lines[0].links.map(\.range)))，光标 \(caret())，这里=\(String(describing: c.styler.link(at: firstURL.location + 2)))，行=\(c.styler.lines.count) 行首=\(c.styler.lines[0].range.location)" })
        c.styler.scanPendingLinks()
        waitLinkScan()
        let wholeLine = (tv.string as NSString).substring(with: c.styler.lines[0].range)
        check(!c.styler.lines[0].linksPending && c.styler.lines[0].links == MarkdownParser.detectLinks(in: wholeLine),
              "编辑器:长行最终的裸链接与整行当场识别一致", { "\(c.styler.lines[0].links) 对 \(MarkdownParser.detectLinks(in: wholeLine))" })
        sameAsFresh("编辑器:核对后属性与整篇重排一致")
        // 扫描还没回来文本又变了:过期的结果不采用(按当前文本重新排一次就是对的)
        tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
        tv.insertText(" https://later.example.net/y", replacementRange: tv.selectedRange())
        c.styler.scanPendingLinks()
        tv.insertText("又改了", replacementRange: tv.selectedRange())
        c.styler.scanPendingLinks()
        waitLinkScan()
        let lineNow = (tv.string as NSString).substring(with: c.styler.lines[0].range)
        check(c.styler.lines.allSatisfy { !$0.linksPending } && c.styler.lines[0].links == MarkdownParser.detectLinks(in: lineNow),
              "编辑器:扫描期间文本又变了,以最后一次为准", { String(describing: c.styler.lines[0].links.map(\.url)) })
        sameAsFresh("编辑器:连续改动后属性与整篇重排一致")
        // 整行换掉(切换笔记、恢复版本):旧行剩不下什么,当场识别
        box.text = "短的一行 https://swap.example.com/z"
        c.update(text: text, isFocused: focus, isEnabled: true, placeholder: "")
        let swapURL = ns(box.text).range(of: "https://swap.example.com/z")
        check(c.styler.link(at: swapURL.location + 2)?.absoluteString == "https://swap.example.com/z" && c.styler.lines.allSatisfy { !$0.linksPending },
              "编辑器:整行换掉时裸链接当场识别", { "" })
        sameAsFresh("编辑器:切换笔记后属性与整篇重排一致")

        // 删字或替换变短时的样式缓存边界(v0.3.5):不能把编辑后终点误当旧终点导致假链接残留或整行隐形
        load("Title\n`z`a.com `x`", caret: 0)
        let dotComRange = ns(tv.string).range(of: ".com ")
        let aPos = dotComRange.location - 1
        st.replaceCharacters(in: dotComRange, with: "")
        check(tv.string == "Title\n`z`a`x`" && st.attribute(.noteLink, at: aPos, effectiveRange: nil) == nil
              && st.attribute(.underlineStyle, at: aPos, effectiveRange: nil) == nil,
              "编辑器:删掉裸链接后缀后普通字母不残留链接和下划线", { "\(String(describing: st.attribute(.noteLink, at: aPos, effectiveRange: nil)))" })
        sameAsFresh("编辑器:删掉裸链接后缀后属性与整篇重排一致")

        let boldThenTail = "**" + String(repeating: "a", count: 35) + "** 123456789"
        load("Title\n" + boldThenTail, caret: 0)
        let line1Start = ns(tv.string).range(of: boldThenTail).location
        st.replaceCharacters(in: NSRange(location: line1Start, length: (boldThenTail as NSString).length), with: "hello12345")
        let replacedFont = st.attribute(.font, at: line1Start, effectiveRange: nil) as? NSFont
        let replacedColor = st.attribute(.foregroundColor, at: line1Start, effectiveRange: nil) as? NSColor
        check((replacedFont?.pointSize ?? 0) >= 10 && replacedColor != .clear,
              "编辑器:选中加粗及后续正文替换成更短文字后,新文字保持正常可见(不隐形)",
              { "font=\(replacedFont?.pointSize ?? -1), clear=\(replacedColor == .clear)" })
        sameAsFresh("编辑器:选中加粗加正文替换变短后属性与整篇重排一致")

        // 代码围栏变动导致后面未改动行跟着重排(delta != 0)
        load("Title\n```\ncodeLine1\n```\n**123456**abcdefghijkl", caret: 0)
        let openFence = ns(tv.string).range(of: "```\n")
        st.replaceCharacters(in: openFence, with: "plainPrefix123456\n")
        sameAsFresh("编辑器:删掉开围栏且偏移变化后,后续行属性与整篇重排一致")

        // 输入法组词期间不回写未确认拼音,SwiftUI 刷新也不冲掉组词;结束组词后立刻回写(v0.3.5)
        load("前缀", caret: 2)
        tv.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: 2, length: 0))
        check(tv.hasMarkedText() && box.text == "前缀",
              "编辑器:输入法组词期间不把未确认拼音回写到草稿", { "marked=\(tv.hasMarkedText()), box=\(esc(box.text))" })
        c.update(text: text, isFocused: focus, isEnabled: true, placeholder: "")
        check(tv.hasMarkedText() && tv.string == "前缀nihao",
              "编辑器:输入法组词期间界面重绘不冲掉未确认拼音", { "marked=\(tv.hasMarkedText()), tv=\(esc(tv.string))" })
        tv.unmarkText()
        check(!tv.hasMarkedText() && box.text == "前缀nihao",
              "编辑器:输入法结束组词(按回车提交原文)后立刻同步到草稿", { "marked=\(tv.hasMarkedText()), box=\(esc(box.text))" })

        win.orderOut(nil)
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

/// 只存内存的 UserDefaults:测试不往 ~/Library/Preferences 里留 plist。
/// 正式的 suite 一经写入,cfprefsd 就会落盘;removePersistentDomain 之后磁盘上也只剩一个空壳文件。
final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]

    override func object(forKey defaultName: String) -> Any? { values[defaultName] }
    override func string(forKey defaultName: String) -> String? { values[defaultName] as? String }
    override func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
    override func set(_ value: Double, forKey defaultName: String) { values[defaultName] = value }
    override func set(_ value: Int, forKey defaultName: String) { values[defaultName] = value }
    override func set(_ value: Bool, forKey defaultName: String) { values[defaultName] = value }
    override func removeObject(forKey defaultName: String) { values[defaultName] = nil }
}
