// 闪记 — 数据层
// 每条笔记 = 文件夹里的一个 .md 文件;历史快照在 .history/<文件名>/ 下。
// 设计原则(来自竞品调研):数据可迁出、标签扁平、搜索优先、零配置。

import Foundation

// MARK: - 纯文本工具

let tagRegex = try! NSRegularExpression(pattern: "#([\\p{L}\\p{N}_-]{1,32})")

/// 从正文提取标签(去重,保持出现顺序)
func extractTags(from text: String) -> [String] {
    let ns = text as NSString
    let range = NSRange(location: 0, length: ns.length)
    var seen = Set<String>()
    var result: [String] = []
    for m in tagRegex.matches(in: text, range: range) {
        let tag = ns.substring(with: m.range(at: 1))
        if seen.insert(tag).inserted { result.append(tag) }
    }
    return result
}

/// 第一行非空文本(作为标题)
func firstNonEmptyLine(_ text: String) -> String {
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
        let t = line.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { return t }
    }
    return ""
}

/// 第二行非空文本(列表预览)
func previewLine(_ text: String) -> String {
    var found = 0
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
        let t = line.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty {
            found += 1
            if found == 2 { return t }
        }
    }
    return ""
}

/// 文件名安全化(标题 → 文件名)
func slug(_ title: String) -> String {
    let bad = CharacterSet(charactersIn: "/:\\*?\"<>|#\n\r\t")
    let cleaned = title.components(separatedBy: bad).joined(separator: "-")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return cleaned.isEmpty ? "未命名" : String(cleaned.prefix(40))
}

// MARK: - 日期格式

func formatListDate(_ d: Date) -> String {
    let cal = Calendar.current
    let f = DateFormatter()
    if cal.isDateInToday(d) {
        f.dateFormat = "HH:mm"
        return f.string(from: d)
    }
    if cal.isDateInYesterday(d) {
        f.dateFormat = "'昨天' HH:mm"
        return f.string(from: d)
    }
    if cal.component(.year, from: d) == cal.component(.year, from: Date()) {
        f.dateFormat = "M月d日"
        return f.string(from: d)
    }
    f.dateFormat = "yyyy年M月d日"
    return f.string(from: d)
}

func formatFullDate(_ d: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyy年M月d日 HH:mm:ss"
    return f.string(from: d)
}

func clockString(_ d: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "HH:mm"
    return f.string(from: d)
}

// MARK: - 数据模型

struct Note: Identifiable, Hashable {
    var id: String          // 文件名(不含 .md)
    var url: URL
    var title: String
    var preview: String
    var tags: [String]
    var updatedAt: Date
    var charCount: Int
}

struct TagItem: Hashable {
    let tag: String
    let count: Int
}

struct HistoryEntry {
    let date: Date
    let content: String
}

// MARK: - 存储

/// 每条笔记一个 .md 文件;版本快照最多 20 份/条。
final class NoteStore: ObservableObject {
    @Published var notes: [Note] = []
    @Published var selectedId: String?
    @Published var draft = ""
    @Published var query = ""
    @Published var tagFilter: String?
    @Published var saveStatus = ""

    let folder: URL
    private let historyFolder: URL
    private var contentCache: [String: String] = [:]
    private var saveTask: Task<Void, Never>?
    private var pinnedIds: Set<String> = []

    static let maxVersions = 20
    private static let snapshotInterval: TimeInterval = 300   // 小改动 5 分钟一份
    private static let snapshotBigChange = 300                // 大改动(字符差)实时一份

    init(directory: URL? = nil) {
        let fm = FileManager.default
        if let d = directory {
            folder = d
        } else if let env = ProcessInfo.processInfo.environment["SHANJI_DIR"], !env.isEmpty {
            folder = URL(fileURLWithPath: env, isDirectory: true)
        } else {
            let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            folder = docs.appendingPathComponent("闪记", isDirectory: true)
        }
        historyFolder = folder.appendingPathComponent(".history", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try? fm.createDirectory(at: historyFolder, withIntermediateDirectories: true)
        loadPins()
        loadAll()
        seedWelcomeIfNeeded()
        let saved = UserDefaults.standard.string(forKey: "shanji.lastSelected")
        if let s = saved, notes.contains(where: { $0.id == s }) {
            select(s)
        } else {
            select(notes.first?.id)
        }
    }

    // MARK: 置顶(.pins.json 与笔记同目录,纯文本可迁出)

    private var pinsURL: URL { folder.appendingPathComponent(".pins.json") }

    private func loadPins() {
        if let data = try? Data(contentsOf: pinsURL),
           let arr = try? JSONDecoder().decode([String].self, from: data) {
            pinnedIds = Set(arr)
        }
    }

    private func savePins() {
        let arr = Array(pinnedIds).sorted()
        if let data = try? JSONEncoder().encode(arr) {
            try? data.write(to: pinsURL)
        }
    }

    func isPinned(_ id: String) -> Bool { pinnedIds.contains(id) }

    func togglePin(_ id: String) {
        if pinnedIds.contains(id) { pinnedIds.remove(id) } else { pinnedIds.insert(id) }
        savePins()
        sortNotes()
    }

    var pinnedVisibleNotes: [Note] { visibleNotes.filter { pinnedIds.contains($0.id) } }
    var unpinnedVisibleNotes: [Note] { visibleNotes.filter { !pinnedIds.contains($0.id) } }

    /// flomo 式随机回顾:跳到另一条随机笔记(只有一条时选它自己)
    @discardableResult
    func reviewRandom() -> String? {
        let pool = notes.filter { $0.id != selectedId }
        guard let pick = pool.randomElement() ?? notes.first else { return nil }
        select(pick.id)
        return pick.id
    }

    /// 全部备份:把整个笔记目录(含 .pins.json 与 .history)打成 zip
    @discardableResult
    func exportBackup(to destination: URL) -> Bool {
        let fm = FileManager.default
        try? fm.removeItem(at: destination)
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-r", "-q", destination.path, "."]
        zip.currentDirectoryURL = folder
        do {
            try zip.run()
            zip.waitUntilExit()
            guard zip.terminationStatus == 0 else { return false }
            let size = (try? fm.attributesOfItem(atPath: destination.path))
                .flatMap { $0[.size] as? Int } ?? 0
            return size > 0
        } catch {
            return false
        }
    }

    // MARK: 读取

    func loadAll() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var list: [Note] = []
        contentCache = [:]
        for url in files where url.pathExtension == "md" && !url.lastPathComponent.hasPrefix(".") {
            guard let content = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let id = url.deletingPathExtension().lastPathComponent
            contentCache[id] = content
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            list.append(makeNote(id: id, url: url, content: content, mtime: mtime))
        }
        list.sort { $0.updatedAt > $1.updatedAt }
        notes = list
    }

    private func makeNote(id: String, url: URL, content: String, mtime: Date) -> Note {
        let title = firstNonEmptyLine(content)
        return Note(id: id,
                    url: url,
                    title: title.isEmpty ? "新笔记" : title,
                    preview: previewLine(content),
                    tags: extractTags(from: content),
                    updatedAt: mtime,
                    charCount: content.count)
    }

    var currentNote: Note? { notes.first { $0.id == selectedId } }

    var visibleNotes: [Note] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return notes.filter { n in
            if let t = tagFilter, !n.tags.contains(t) { return false }
            if !q.isEmpty {
                let inTitle = n.title.lowercased().contains(q)
                let inBody = (contentCache[n.id] ?? "").lowercased().contains(q)
                if !inTitle && !inBody { return false }
            }
            return true
        }
    }

    var allTags: [TagItem] {
        var counts: [String: Int] = [:]
        for n in notes { for t in n.tags { counts[t, default: 0] += 1 } }
        return counts
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .map { TagItem(tag: $0.key, count: $0.value) }
    }

    // MARK: 选中 / 新建

    func select(_ id: String?) {
        flushPendingSave()
        selectedId = id
        guard let id else { draft = ""; return }
        draft = contentCache[id] ?? readContent(id)
        if let n = notes.first(where: { $0.id == id }) {
            saveStatus = "已打开 · \(clockString(n.updatedAt))"
        }
        UserDefaults.standard.set(id, forKey: "shanji.lastSelected")
    }

    private func readContent(_ id: String) -> String {
        let url = folder.appendingPathComponent(id + ".md")
        let c = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        contentCache[id] = c
        return c
    }

    /// 新建:已有空笔记就复用,避免堆积空文件
    func createNote() {
        flushPendingSave()
        if let empty = notes.first(where: { (contentCache[$0.id] ?? "") == "" }) {
            select(empty.id)
            return
        }
        var name = "未命名"
        var url = folder.appendingPathComponent(name + ".md")
        var i = 2
        while FileManager.default.fileExists(atPath: url.path) {
            name = "未命名-\(i)"
            url = folder.appendingPathComponent(name + ".md")
            i += 1
        }
        try? "".write(to: url, atomically: true, encoding: .utf8)
        loadAll()
        select(url.deletingPathExtension().lastPathComponent)
    }

    // MARK: 保存

    func scheduleSave() {
        guard selectedId != nil else { return }
        saveTask?.cancel()
        saveStatus = "保存中…"
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            self?.flushPendingSave()
        }
    }

    /// 立即把草稿写盘(取消尚未执行的定时任务)
    func flushPendingSave() {
        saveTask?.cancel()
        saveTask = nil
        if let id = selectedId { saveNow(id: id) }
    }

    func saveNow(id: String) {
        guard selectedId == id else { return }
        let content = draft
        let old = contentCache[id] ?? ""
        guard content != old else { return }
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        let url = notes[idx].url
        maybeSnapshot(id: id, old: old, new: content)
        try? content.write(to: url, atomically: true, encoding: .utf8)
        contentCache[id] = content
        renameIfNeeded(id: id)
        if let newId = selectedId, let i = notes.firstIndex(where: { $0.id == newId }) {
            let u = notes[i].url
            let mtime = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            let c = contentCache[newId] ?? content
            notes[i] = makeNote(id: newId, url: u, content: c, mtime: mtime)
        }
        sortNotes()
        saveStatus = "已保存 \(clockString(Date()))"
    }

    private func sortNotes() {
        // 置顶优先,组内按修改时间倒序
        notes.sort { a, b in
            let pa = pinnedIds.contains(a.id), pb = pinnedIds.contains(b.id)
            if pa != pb { return pa }
            return a.updatedAt > b.updatedAt
        }
    }

    /// 内容首次有标题时,把「未命名」文件改成标题名;之后文件名保持稳定
    private func renameIfNeeded(id: String) {
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        let current = notes[idx].id
        let isDefault = current == "未命名" || current.hasPrefix("未命名-")
        guard isDefault else { return }
        let title = firstNonEmptyLine(contentCache[id] ?? "")
        guard !title.isEmpty else { return }
        var target = slug(title)
        var url = folder.appendingPathComponent(target + ".md")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) && url != notes[idx].url {
            target = "\(slug(title))-\(n)"
            url = folder.appendingPathComponent(target + ".md")
            n += 1
        }
        guard url != notes[idx].url else { return }
        try? FileManager.default.moveItem(at: notes[idx].url, to: url)
        contentCache[target] = contentCache[id]
        contentCache.removeValue(forKey: id)
        notes[idx].id = target
        notes[idx].url = url
        // 置顶 id 跟随改名
        if pinnedIds.remove(id) != nil { pinnedIds.insert(target); savePins() }
        if selectedId == id { selectedId = target }
        UserDefaults.standard.set(target, forKey: "shanji.lastSelected")
    }

    // MARK: 快照 / 历史

    private func historyFiles(id: String) -> [URL] {
        let dir = historyFolder.appendingPathComponent(id, isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "md" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func maybeSnapshot(id: String, old: String, new: String) {
        guard !old.isEmpty else { return }
        let dir = historyFolder.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let existing = historyFiles(id: id)
        let now = Date()
        // 小改动 5 分钟一份;大改动实时一份
        if let lastURL = existing.last,
           let lastDate = (try? lastURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
           now.timeIntervalSince(lastDate) < Self.snapshotInterval,
           abs(new.count - old.count) < Self.snapshotBigChange {
            return
        }
        let stampName = Self.filenameStamp(now) + ".md"
        try? old.write(to: dir.appendingPathComponent(stampName), atomically: true, encoding: .utf8)
        if existing.count >= Self.maxVersions, let oldest = existing.first {
            try? FileManager.default.removeItem(at: oldest)
        }
    }

    func historyEntries(id: String) -> [HistoryEntry] {
        historyFiles(id: id).reversed().compactMap { url in
            guard let c = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            let d = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            return HistoryEntry(date: d, content: c)
        }
    }

    /// 恢复历史版本:当前内容会由 saveNow 的快照逻辑自动存档
    func restore(_ entry: HistoryEntry) {
        guard let id = selectedId else { return }
        draft = entry.content
        saveNow(id: id)
    }

    static func filenameStamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HH-mm-ss-SSS"
        return f.string(from: d)
    }

    // MARK: 删除 / 欢迎笔记

    /// 移到废纸篓(可在 Finder 找回)
    func deleteSelected() {
        flushPendingSave()
        guard let id = selectedId, let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        let url = notes[idx].url
        try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
        try? FileManager.default.removeItem(at: historyFolder.appendingPathComponent(id, isDirectory: true))
        contentCache.removeValue(forKey: id)
        notes.remove(at: idx)
        if pinnedIds.remove(id) != nil { savePins() }
        selectedId = nil
        select(notes.first?.id)
    }

    private func seedWelcomeIfNeeded() {
        let hasMd = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .contains { $0.pathExtension == "md" }
        guard !hasMd else { return }
        let welcome = """
        欢迎使用闪记

        打开即写,自动保存。每条笔记就是这个文件夹里的一个 .md 文件,数据完全属于你。

        小技巧:
        · 第一行会自动作为标题,也会成为文件名
        · 正文里输入 #标签 即可归类,支持中文
        · ⌘N 新建 · ⌘F 搜索 · ⌘S 立即保存
        · 编辑器右上角「时钟」可查看并恢复最近 20 份快照
        · 删除的笔记进了废纸篓,可以找回

        删掉这条,从空白开始。
        """
        try? welcome.write(to: folder.appendingPathComponent("欢迎使用闪记.md"), atomically: true, encoding: .utf8)
        loadAll()
    }
}
