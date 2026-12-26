// bench.swift — 闪记性能基准
// 编译参数与应用的 build.sh 一致（-O），只用 NoteStore / EditorStyle / NoteEditor 三个源文件，不开真实窗口。
// 用法：bench <模式>
//   store   数据层：启动、搜索、切笔记、同步、保存
//   type    编辑器：打开笔记、打字、回车续行、移动光标、长段落打字
//   open    打开笔记的耗时随行数怎么长
//   search  搜索时持续按键（循环，供 sample 抓热点）
//   search2 搜索各环节的单独耗时
//   meta    启动时每篇笔记的耗时拆解
//   all     store + type
//   longtype <次数> / longmid <次数>   只在 6000 字的长段落里打字（段尾 / 段中间），循环，供 sample 抓热点
import Foundation
import AppKit
import SwiftUI

/// 只存内存的 UserDefaults（与 test.swift 里的同名类相同）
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

func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
func ms(_ a: UInt64, _ b: UInt64) -> Double { Double(b - a) / 1e6 }
func median(_ a: [Double]) -> Double { let s = a.sorted(); return s[s.count / 2] }
func p95(_ a: [Double]) -> Double { let s = a.sorted(); return s[min(s.count - 1, Int(Double(s.count) * 0.95))] }
func stat(_ a: [Double]) -> String { guard !a.isEmpty else { return "—" }; return String(format: "中位 %.2f · P95 %.2f · 最大 %.2f ms", median(a), p95(a), a.max()!) }
/// 把主队列里已经排队的块跑完（应用里延后的显隐更新就是排进去的）
func drainMainQueue() {
    var done = false
    DispatchQueue.main.async { done = true; CFRunLoopStop(CFRunLoopGetMain()) }
    while !done { CFRunLoopRun() }
}

let PARAS = [
    "今天把性能基线建起来了：先定义用户真正感知的指标，从双击图标到第一帧内容出现、从按键到字符上屏、滚动时掉帧的数量，然后逐项记录当前值，再动手改动。每一次改动都要回到同一套测量上对比，避免凭感觉调参。",
    "The renderer pipeline runs on a single thread. Parsing, layout, paint and script execution all compete for the same main thread, so any long synchronous task directly delays the next frame. Breaking work into small chunks keeps the interface responsive.",
    "- 先测量后优化：**基线**比猜测可靠，`perf` 和 `sample` 是最基本的工具",
    "- [ ] 把长文档的分片渲染做完，参考 [渲染性能指南](https://example.com/a/b) 里的做法",
    "> 缓存一致性的代价常常被低估。文件被外部修改、目录被重命名，这些情况都要让缓存及时失效。",
    "会议纪要：接口人对齐了 **发布流程**，`release.sh` 只改打包产物里的版本号，源码里的 `Info.plist` 要手动同步，下次发版前记得检查。",
]

/// 生成一篇笔记正文：首行标题 + 若干段落（带行内标记、清单、标签）
func makeNote(_ i: Int, lines: Int) -> String {
    var out = ["第 \(i) 条笔记：性能基线与测量方法 \(i % 3 == 0 ? "#工作 #性能" : "#生活")", ""]
    while out.count < lines {
        out.append(PARAS[(out.count + i) % PARAS.count])
        out.append("")
    }
    return out.joined(separator: "\n")
}

@main
struct Bench {
    @MainActor
    static func main() {
        let which = CommandLine.arguments.dropFirst().first ?? "all"
        _ = NSApplication.shared
        if which == "store" || which == "all" { storeBench() }
        if which == "type" || which == "all" { typeBench() }
        if which == "open" { openBench() }
        if which == "search" { searchMicro() }
        if which == "search2" { searchLoop() }
        if which == "meta" { loadMicro() }
        if which == "longtype" { longType(iterations: Int(CommandLine.arguments.dropFirst(2).first ?? "") ?? 2000) }
        if which == "longmid" { longType(iterations: Int(CommandLine.arguments.dropFirst(2).first ?? "") ?? 2000, middle: true) }
    }

    // ---------- 长段落打字（供 sample 采样用：反复在同一段里打字） ----------
    @MainActor
    static func longType(iterations: Int, middle: Bool = false) {
        final class Box { var text = ""; var focus = true }
        let c = NoteEditorController(settings: EditorSettings(defaults: MemoryDefaults()))
        let win = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 640, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        c.scrollView.frame = NSRect(x: 0, y: 0, width: 640, height: 500)
        win.contentView = c.scrollView
        win.orderBack(nil)
        let box = Box()
        let text = Binding<String>(get: { box.text }, set: { box.text = $0 })
        let focus = Binding<Bool>(get: { box.focus }, set: { box.focus = $0 })
        let tv = c.textView, lm = tv.layoutManager!, tc = tv.textContainer!
        let visible = NSRect(x: 0, y: 0, width: 640, height: 500)
        let para = String(repeating: "中文段落里夹着 **加粗** 和 `代码` 以及 [链接](https://example.com)，", count: 125)
        let s = "长段落\n\n" + para + "\n"
        box.text = s
        c.update(text: text, isFocused: focus, isEnabled: true, placeholder: "")
        tv.setSelectedRange(NSRange(location: middle ? ("长段落\n\n" as NSString).length + para.count / 2 : (s as NSString).length - 1, length: 0))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let cs = ["性", "能", "测"]
        var total = 0.0
        for k in 0..<iterations {
            let t0 = now()
            tv.insertText(cs[k % 3], replacementRange: tv.selectedRange())
            total += ms(t0, now())
            lm.ensureLayout(forBoundingRect: visible, in: tc)
        }
        print(String(format: "长段落（%d 字）每键插入中位约 %.2f ms（平均）", para.count, total / Double(iterations)))
        _ = drainMainQueue
    }

    // ---------- F. 启动时每篇笔记的耗时拆解 ----------
    @MainActor
    static func loadMicro() {
        let n = 1000
        let dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("shanji-bench-meta-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for i in 0..<n { try? makeNote(i, lines: 14).write(to: dir.appendingPathComponent("笔记-\(i).md"), atomically: true, encoding: .utf8) }
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])) ?? []
        func t(_ label: String, _ op: () -> Void) { let a = now(); op(); print(String(format: "  %@：%.1f ms（%.0f 微秒/篇）", label, ms(a, now()), ms(a, now()) * 1000 / Double(n))) }
        var sink = 0
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        t("列目录（预取属性）") { sink += ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys))) ?? []).count }
        let known = NoteStore.diskMeta(in: dir) ?? [:]
        t("定时比对（列目录 + 预取属性 + 逐篇比对；应用在前台时后台每 3 秒一次）") { if NoteStore.diskDiffers(folder: dir, known: known) == true { sink += 1 } }
        t("resourceValues（预取缓存）") { for u in urls { if let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) { sink += v.fileSize ?? 0 } } }
        t("attributesOfItem（stat）") { for u in urls { sink += (try? fm.attributesOfItem(atPath: u.path).count) ?? 0 } }
        var texts: [String] = []
        t("String(contentsOf:) 裸读") { for u in urls { texts.append((try? String(contentsOf: u, encoding: .utf8)) ?? "") } }
        t("NSFileCoordinator 协调读") {
            for u in urls {
                let c = NSFileCoordinator(filePresenter: nil)
                c.coordinate(readingItemAt: u, options: .withoutChanges, error: nil) { url in _ = try? String(contentsOf: url, encoding: .utf8) }
            }
        }
        t("协调但不读（每个新建实例，空 accessor）") {
            for u in urls {
                let c = NSFileCoordinator(filePresenter: nil)
                c.coordinate(readingItemAt: u, options: .withoutChanges, error: nil) { _ in }
            }
        }
        t("NSFileCoordinator 协调读（复用同一个实例）") {
            let c = NSFileCoordinator(filePresenter: nil)
            for u in urls {
                c.coordinate(readingItemAt: u, options: .withoutChanges, error: nil) { url in _ = try? String(contentsOf: url, encoding: .utf8) }
            }
        }
        func readWith(_ c: NSFileCoordinator, _ u: URL) {
            c.coordinate(readingItemAt: u, options: .withoutChanges, error: nil) { url in
                sink += (try? String(contentsOf: url, encoding: .utf8).count) ?? 0
            }
        }
        t("批量准备 + 嵌套 coordinate（同一个实例）") {
            let c = NSFileCoordinator(filePresenter: nil)
            try? c.prepare(forReadingItemsAt: urls, options: [.withoutChanges], writingItemsAt: [], options: [], error: nil) { _ in
                for u in urls { readWith(c, u) }
            }
        }
        t("批量准备 + 嵌套 coordinate（每个文件新建实例）") {
            try? NSFileCoordinator(filePresenter: nil).prepare(forReadingItemsAt: urls, options: [.withoutChanges], writingItemsAt: [], options: [], error: nil) { _ in
                for u in urls { readWith(NSFileCoordinator(filePresenter: nil), u) }
            }
        }
        t("FileHandle 只读前 4KB") {
            for u in urls { if let h = try? FileHandle(forReadingFrom: u) { sink += (try? h.read(upToCount: 4096)?.count) ?? 0; try? h.close() } }
        }
        t("makeNote 各部分") {
            for s in texts {
                sink += firstNonEmptyLine(s).count
                sink += previewLine(s).count
                sink += extractTags(from: s).count
                sink += s.count
            }
        }
        t("  ├ firstNonEmptyLine") { for s in texts { sink += firstNonEmptyLine(s).count } }
        t("  ├ previewLine") { for s in texts { sink += previewLine(s).count } }
        t("  │  └ stripMarkdownForPreview（只对第二段）") { for s in texts { let l = s.split(separator: "\n", omittingEmptySubsequences: true); if l.count > 2 { sink += stripMarkdownForPreview(String(l[2])).count } } }
        t("  ├ extractTags") { for s in texts { sink += extractTags(from: s).count } }
        t("  └ text.count") { for s in texts { sink += s.count } }
        t("小写 + NFC（搜索用的归一化）") { for s in texts { sink += s.lowercased().precomposedStringWithCanonicalMapping.count } }
        try? fm.removeItem(at: dir)
    }

    // ---------- E. 搜索的持续按键（给 sample 抓热点）----------
    @MainActor
    static func searchLoop() {
        let n = 3000
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("shanji-bench-loop-\(UUID().uuidString)", isDirectory: true)
        let dir = base.appendingPathComponent("n", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for i in 0..<n { try? makeNote(i, lines: 14).write(to: dir.appendingPathComponent("笔记-\(i).md"), atomically: true, encoding: .utf8) }
        let store = NoteStore(directory: dir, defaults: MemoryDefaults())
        store.query = "性"
        let qs = ["性能", "性能基", "性能基线", "缓存", "zzzz", "性"]
        fflush(stdout)
        var k = 0
        let a = now()
        while ms(a, now()) < 6000 { store.query = qs[k % qs.count]; k += 1 }
        print("  6 秒内按键 \(k) 次，平均 \(String(format: "%.2f", 6000.0 / Double(k))) ms/键")
        try? FileManager.default.removeItem(at: base)
    }

    // ---------- D. 搜索各环节的单独耗时（定位每键成本的来源）----------
    @MainActor
    static func searchMicro() {
        let bodies = (0..<3000).map { makeNote($0, lines: 14) }
        let lowers = bodies.map { $0.lowercased() }
        let titles = bodies.map { firstNonEmptyLine($0) }
        for q in ["性", "性能", "zzzz"] {
            func t(_ label: String, _ n: Int, _ op: () -> Void) {
                let a = now()
                for _ in 0..<n { op() }
                print(String(format: "  「%@」%@：%.2f ms", q, label, ms(a, now()) / Double(n)))
            }
            let ql = q.lowercased()
            var sink = 0
            t("lowercased() 全部正文", 5) { for b in bodies { sink += b.lowercased().count } }
            t("小写正文 String.contains", 10) { for l in lowers { if l.contains(ql) { sink += 1 } } }
            t("小写正文 UTF-8 子串查找", 10) {
                var qv = ql
                qv.withUTF8 { needle in
                    for l in lowers {
                        var lv = l
                        lv.withUTF8 { hay in
                            if let r = hay.firstRange(of: needle) { sink += r.count }
                        }
                    }
                }
            }
            t("标题 lowercased + contains", 10) { for ti in titles { if ti.lowercased().contains(ql) { sink += 1 } } }
        }
        // 结果数组的比较：Note 是结构体，== 会逐字段比字符串和 URL
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("shanji-bench-micro")
        let a = (0..<3000).map { Note(id: "笔记-\($0)", url: dir.appendingPathComponent("笔记-\($0).md"), title: titles[$0], preview: "x", tags: ["a"], updatedAt: Date(), charCount: 1) }
        let b = a.map { $0 } // 新数组、新存储：等于筛选结果那种情况
        var sink2 = 0
        for _ in 0..<3 { if a == b { sink2 += 1 } }
        let a0 = now()
        for _ in 0..<10 { if a == b { sink2 += 1 } }
        print(String(format: "  3000 个 Note 的数组 == 比较（新存储）：%.2f ms", ms(a0, now()) / 10))
        let a1 = now()
        for _ in 0..<10 { if a.count == b.count && zip(a, b).allSatisfy({ $0.id == $1.id }) { sink2 += 1 } }
        print(String(format: "  3000 个 Note 只比 id：%.3f ms", ms(a1, now()) / 10))
        var u0 = 0
        let a2 = now()
        for _ in 0..<10 { for x in a { for y in b.prefix(300) { if x.url == y.url { u0 += 1 } } } }
        print(String(format: "  URL == URL：%.2f 微秒/次", ms(a2, now()) * 1000 / 900000))
        _ = sink2
    }

    // ---------- C. 打开笔记的耗时随行数怎么长（给 sample 抓热点用）----------
    @MainActor
    static func openBench() {
        final class Box { var text = ""; var focus = true }
        let c = NoteEditorController(settings: EditorSettings(defaults: MemoryDefaults()))
        let win = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 640, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        c.scrollView.frame = NSRect(x: 0, y: 0, width: 640, height: 500)
        win.contentView = c.scrollView
        win.orderBack(nil)
        let box = Box()
        let text = Binding<String>(get: { box.text }, set: { box.text = $0 })
        let focus = Binding<Bool>(get: { box.focus }, set: { box.focus = $0 })
        _ = win.makeFirstResponder(c.textView)
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        for lines in [300, 600, 1200, 2400] {
            box.text = "" // 先切到空笔记，保证下一篇真的走重新加载
            c.update(text: text, isFocused: focus, isEnabled: true, placeholder: "")
            settle()
            let s = makeNote(1, lines: lines)
            box.text = s
            let t = now()
            c.update(text: text, isFocused: focus, isEnabled: true, placeholder: "")
            settle()
            print("  \(lines) 行 / \(s.count) 字：打开 \(String(format: "%.0f", ms(t, now()))) ms")
            fflush(stdout)
        }
    }

    // ---------- A. 数据层：启动、搜索、切笔记、同步、保存 ----------
    @MainActor
    static func storeBench() {
        print("━━━ A. NoteStore（每篇约 \(makeNote(0, lines: 14).count) 字）━━━")
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("shanji-bench-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        for n in [20, 300, 1000, 3000] {
            let dir = base.appendingPathComponent("n\(n)", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for i in 0..<n { try? makeNote(i, lines: 14).write(to: dir.appendingPathComponent("笔记-\(i).md"), atomically: true, encoding: .utf8) }
            let t0 = now()
            let store = NoteStore(directory: dir, defaults: MemoryDefaults())
            let initMs = ms(t0, now())
            RunLoop.main.run(until: Date().addingTimeInterval(0.6)) // 给后台预热搜索索引留时间
            var line = "  \(n) 篇：启动 init \(String(format: "%.1f", initMs)) ms（\(String(format: "%.3f", initMs / Double(n))) ms/篇）"
            var per: [Double] = []
            var detail: [String] = []
            for q in ["性", "性", "性能", "性能基", "性能基线", "缓存", "zzzz", "性"] {
                let t = now()
                store.query = q
                let v = ms(t, now())
                per.append(v)
                detail.append("\(q)=\(String(format: "%.1f", v))")
            }
            print("       逐个查询（毫秒）：" + detail.joined(separator: " "))
            store.query = ""
            line += "｜搜索每键 \(stat(per))"
            // 多量几次取中位：只量一次的话，紧跟在搜索循环后面的这一次会受机器状态影响，看不出快慢
            var tag: [Double] = []
            for _ in 0..<5 {
                let t = now()
                store.tagFilter = "工作"
                store.tagFilter = nil
                tag.append(ms(t, now()))
            }
            line += "｜标签过滤 \(stat(tag))"
            var sel: [Double] = []
            for k in 0..<8 {
                let id = store.notes[(k * 37 + 5) % store.notes.count].id
                let t = now()
                store.select(id)
                sel.append(ms(t, now()))
            }
            line += "｜切笔记 \(stat(sel))"
            var sync: [Double] = []
            for _ in 0..<5 { let t = now(); store.syncExternalEdits(); sync.append(ms(t, now())) }
            line += "｜syncExternalEdits \(stat(sync))"
            print(line)
            var save: [Double] = []
            for k in 0..<12 {
                store.draft += "字\(k)"
                let t = now()
                _ = store.flushPendingSave()
                save.append(ms(t, now()))
            }
            print("       自动保存落盘（正文 \(store.draft.count) 字）\(stat(save))")
        }
    }

    // ---------- B. 编辑器：打开、打字、移动光标 ----------
    @MainActor
    static func typeBench() {
        print("━━━ B. NoteEditor（窗口 640×500，只布局并绘制可见区域）━━━")
        final class Box { var text = ""; var focus = true }
        let c = NoteEditorController(settings: EditorSettings(defaults: MemoryDefaults()))
        let win = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 640, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        c.scrollView.frame = NSRect(x: 0, y: 0, width: 640, height: 500)
        win.contentView = c.scrollView
        win.orderBack(nil)
        let box = Box()
        let text = Binding<String>(get: { box.text }, set: { box.text = $0 })
        let focus = Binding<Bool>(get: { box.focus }, set: { box.focus = $0 })
        let tv = c.textView, lm = tv.layoutManager!, tc = tv.textContainer!
        let visible = NSRect(x: 0, y: 0, width: 640, height: 500)
        var parts = (sync: 0.0, deferred: 0.0, layout: 0.0, draw: 0.0)
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        func layoutAndDraw() -> (Double, Double) {
            let t2 = now()
            lm.ensureLayout(forBoundingRect: visible, in: tc)
            let t3 = now()
            if let rep = c.scrollView.bitmapImageRepForCachingDisplay(in: c.scrollView.bounds) {
                c.scrollView.cacheDisplay(in: c.scrollView.bounds, to: rep)
            }
            return (ms(t2, t3), ms(t3, now()))
        }
        /// 一键 = 同步插入 + 跑完主队列里延后的更新 + 可见区域排版 + 画一屏
        func measure(_ n: Int, _ op: () -> Void) -> (Double, Double, Double) {
            var sync: [Double] = [], deferred: [Double] = [], layout: [Double] = [], draw: [Double] = [], total: [Double] = []
            for _ in 0..<n {
                let t0 = now()
                op()
                let t1 = now()
                drainMainQueue()
                let t2 = now()
                let (l, d) = layoutAndDraw()
                sync.append(ms(t0, t1)); deferred.append(ms(t1, t2)); layout.append(l); draw.append(d); total.append(ms(t0, now()))
            }
            parts = (median(sync), median(deferred), median(layout), median(draw))
            return (median(total), p95(total), total.max()!)
        }
        func report(_ label: String, _ m: (Double, Double, Double)) {
            print(String(format: "     %@：每键 中位 %.2f · P95 %.2f · 最大 %.2f ms（中位拆分：插入 %.2f / 延后 %.2f / 排版 %.2f / 绘制 %.2f）", label, m.0, m.1, m.2, parts.sync, parts.deferred, parts.layout, parts.draw))
        }
        for lines in [30, 300, 2000, 8000] {
            let s = makeNote(1, lines: lines)
            box.text = s
            let t0 = now()
            c.update(text: text, isFocused: focus, isEnabled: true, placeholder: "")
            _ = win.makeFirstResponder(tv)
            tv.setSelectedRange(NSRange(location: (s as NSString).length, length: 0))
            settle()
            let openMs = ms(t0, now())
            let (l0, d0) = layoutAndDraw()
            var lineOffsets: [Int] = []
            var i = 0
            for ch in s { if ch == "\n" { lineOffsets.append(i) }; i += 1 }
            print("  —— \(lines) 行 / \(s.count) 字 ——")
            print(String(format: "     打开笔记（加载 + 上样式 + 稳定）%.1f ms，首屏排版 %.2f ms，画一屏 %.2f ms", openMs, l0, d0))
            tv.setSelectedRange(NSRange(location: (s as NSString).length, length: 0))
            var k = 0
            let chars: [String] = ["性", "能", "测", "试", "a", "b", "*", "`", " ", "，"]
            report("末尾打字", measure(120) { tv.insertText(String(chars[k % chars.count]), replacementRange: tv.selectedRange()); k += 1 })
            let mid = lineOffsets.isEmpty ? 0 : lineOffsets[lineOffsets.count * 2 / 5]
            tv.setSelectedRange(NSRange(location: mid, length: 0))
            k = 0
            report("中间打字", measure(120) { tv.insertText(String(chars[k % chars.count]), replacementRange: tv.selectedRange()); k += 1 })
            tv.setSelectedRange(NSRange(location: (box.text as NSString).length, length: 0))
            tv.insertText("\n- 项目", replacementRange: tv.selectedRange())
            let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: win.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
            report("回车续行", measure(30) { tv.keyDown(with: enter) })
            var loc = (box.text as NSString).length
            report("光标上下移动", measure(150) {
                loc = max(0, loc - 97)
                tv.setSelectedRange(NSRange(location: loc, length: 0))
            })
            var reopen: [Double] = []
            for _ in 0..<5 {
                let t = now()
                c.update(text: text, isFocused: focus, isEnabled: true, placeholder: "")
                settle()
                let (l, d) = layoutAndDraw()
                reopen.append(ms(t, now()) - l - d)
            }
            print(String(format: "     切回这篇笔记（重新加载 + 上样式）中位 %.1f ms", median(reopen)))
        }
        for len in [200, 1000, 5000] {
            let para = String(repeating: "中文段落里夹着 **加粗** 和 `代码` 以及 [链接](https://example.com)，", count: len / 40)
            let s = "长段落\n\n" + para + "\n"
            box.text = s
            c.update(text: text, isFocused: focus, isEnabled: true, placeholder: "")
            tv.setSelectedRange(NSRange(location: (s as NSString).length - 1, length: 0))
            settle()
            var k = 0
            let cs = ["性", "能", "测"]
            report("单个 \(para.count) 字长段落、在段尾打字", measure(60) { tv.insertText(cs[k % 3], replacementRange: tv.selectedRange()); k += 1 })
            let mid = ("长段落\n\n" as NSString).length + para.count / 2
            tv.setSelectedRange(NSRange(location: mid, length: 0))
            settle()
            var k2 = 0
            report("单个 \(para.count) 字长段落、在段中间打字", measure(60) { tv.insertText(cs[k2 % 3], replacementRange: tv.selectedRange()); k2 += 1 })
        }
    }
}
