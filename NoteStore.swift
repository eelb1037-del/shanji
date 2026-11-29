// 闪记 — 数据层
// 每条笔记 = 文件夹里的一个 .md 文件;历史快照在 .history/<文件名>/ 下。
// 设计原则(来自竞品调研):数据可迁出、标签扁平、搜索优先、零配置。

import Foundation
import AppKit

// MARK: - 纯文本工具

// 井号前不能紧跟字母/数字/下划线/井号/&(排除 URL 锚点、十六进制色值、C# 等)
let tagRegex = try! NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}_#&])#([\\p{L}\\p{N}_-]{1,32})")

/// 纯十六进制色值(#fff / #ffffff)不算标签
private func looksLikeHexColor(_ tag: String) -> Bool {
    tag.range(of: "^[0-9a-fA-F]{3}([0-9a-fA-F]{3})?$", options: .regularExpression) != nil
}

/// 从正文提取标签(去重,保持出现顺序;跳过 ``` 围栏代码块)
func extractTags(from text: String) -> [String] {
    let segments = text.components(separatedBy: "```")
    let prose = segments.enumerated()
        .filter { $0.offset % 2 == 0 }   // 偶数段 = 代码块之外
        .map { $0.element }
        .joined(separator: "\n")
    let ns = prose as NSString
    let range = NSRange(location: 0, length: ns.length)
    var seen = Set<String>()
    var result: [String] = []
    for m in tagRegex.matches(in: prose, range: range) {
        let tag = ns.substring(with: m.range(at: 1))
        if looksLikeHexColor(tag) { continue }
        if seen.insert(tag).inserted { result.append(tag) }
    }
    return result
}

/// 统一换行符(CRLF/CR → LF):否则 split 按 \n 不切分,标题/预览会拿到整篇
func normalizeLineEndings(_ text: String) -> String {
    text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
}

/// 第一行非空文本(作为标题)
func firstNonEmptyLine(_ text: String) -> String {
    for line in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
        let t = line.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { return t }
    }
    return ""
}

/// 第二行非空文本(列表预览)
func previewLine(_ text: String) -> String {
    var found = 0
    for line in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
        let t = line.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty {
            found += 1
            if found == 2 { return t }
        }
    }
    return ""
}

/// 文件名安全化(标题 → 文件名);去掉前导点与首尾的 -/./_,避免「.config 备忘」变成隐藏文件
func slug(_ title: String) -> String {
    let bad = CharacterSet(charactersIn: "/:\\*?\"<>|#\n\r\t")
    var cleaned = title.components(separatedBy: bad).joined(separator: "-")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    while cleaned.hasPrefix(".") { cleaned.removeFirst() }
    while let last = cleaned.last, last == "-" || last == "." || last == "_" { cleaned.removeLast() }
    return cleaned.isEmpty ? "未命名" : String(cleaned.prefix(40))
}

// MARK: - 日期格式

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
@MainActor
final class NoteStore: ObservableObject {
    @Published var notes: [Note] = []
    @Published var selectedId: String?
    @Published var draft = ""
    @Published var query = ""
    @Published var tagFilter: String?
    @Published var saveStatus = ""

    let folder: URL
    let defaults: UserDefaults
    /// 废纸篓可注入(测试避免动真实废纸篓);nil = 系统废纸篓
    var trashHandler: ((URL) throws -> Void)?
    /// 保存失败弹窗开关(测试环境关掉,避免模态框卡住无头进程)
    var showsSaveFailureAlert = true
    private let historyFolder: URL
    private var contentCache: [String: String] = [:]
    private var saveTask: Task<Void, Never>?
    private var pinnedIds: Set<String> = []
    private var didAlertSaveFailure = false

    static let maxVersions = 20
    private static let snapshotInterval: TimeInterval = 300   // 小改动 5 分钟一份
    private static let snapshotBigChange = 300                // 大改动(字符差)实时一份
    private static let autosaveDelay: UInt64 = 350_000_000    // 350ms 防抖

    init(directory: URL? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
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
        let saved = defaults.string(forKey: "shanji.lastSelected")
        if let s = saved, notes.contains(where: { $0.id == s }) {
            select(s)
        } else {
            select(notes.first?.id)
        }
        // 退出前最后兜底:有未落盘的草稿就补一次保存
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushPendingSave() }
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

    /// flomo 式随机回顾:跳到另一条随机笔记(只有一条时选它自己)
    @discardableResult
    func reviewRandom() -> String? {
        let pool = notes.filter { $0.id != selectedId }
        guard let pick = pool.randomElement() ?? notes.first else { return nil }
        select(pick.id)
        return pick.id
    }

    /// 全部备份:整个笔记目录(含 .pins.json/.seeded 与 .history)打成 zip。
    /// 后台执行避免大目录卡 UI;先写临时文件成功后再移到目标,失败不毁旧备份。
    func exportBackup(to destination: URL, completion: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ok = self?.exportBackupSync(to: destination) ?? false
            DispatchQueue.main.async { completion(ok) }
        }
    }

    @discardableResult
    /// discardable result
    nonisolated func exportBackupSync(to destination: URL) -> Bool {
        let fm = FileManager.default
        let tmpZip = fm.temporaryDirectory
            .appendingPathComponent("shanji-backup-\(UUID().uuidString).zip")
        try? fm.removeItem(at: tmpZip)
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.arguments = ["-r", "-q", tmpZip.path, "."]
        zip.currentDirectoryURL = folder
        var ok = false
        do {
            try zip.run()
            zip.waitUntilExit()
            if zip.terminationStatus == 0 {
                try? fm.removeItem(at: destination)
                try? fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: tmpZip, to: destination)
                ok = fm.fileExists(atPath: destination.path)
            }
        } catch {
            ok = false
        }
        try? fm.removeItem(at: tmpZip)
        return ok
    }

    // MARK: 读取

    func loadAll() {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        var list: [Note] = []
        contentCache = [:]
        // 只看 .md:内部文件(.pins.json/.seeded)与 .history 目录天然不匹配;
        // 不再用「点开头」当隐藏判据,否则「.config 备忘.md」这类笔记会消失
        for url in files where url.pathExtension == "md" {
            let content = normalizeLineEndings((try? String(contentsOf: url, encoding: .utf8)) ?? "")
            let id = url.deletingPathExtension().lastPathComponent
            contentCache[id] = content
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            list.append(makeNote(id: id, url: url, content: content, mtime: mtime))
        }
        list.sort { $0.updatedAt > $1.updatedAt }
        notes = list
        validateTagFilter()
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
        defaults.set(id, forKey: "shanji.lastSelected")
    }

    private func readContent(_ id: String) -> String {
        let url = folder.appendingPathComponent(id + ".md")
        let c = normalizeLineEndings((try? String(contentsOf: url, encoding: .utf8)) ?? "")
        contentCache[id] = c
        return c
    }

    /// 标签过滤的来源被删光时自动解除,避免列表空且无 chip 可点
    private func validateTagFilter() {
        if let t = tagFilter, !allTags.contains(where: { $0.tag == t }) {
            tagFilter = nil
        }
    }

    /// 外部编辑感知:磁盘内容与缓存不同、且本地无未保存编辑 → 静默采用(不被自动保存覆盖)
    private func syncExternalEditsIfNeeded() {
        guard let id = selectedId, let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        let cached = contentCache[id] ?? ""
        guard draft == cached else { return }   // 本地有未保存编辑,不覆盖
        let url = notes[idx].url
        guard let diskRaw = try? String(contentsOf: url, encoding: .utf8) else { return }
        let disk = normalizeLineEndings(diskRaw)
        guard disk != cached else { return }
        contentCache[id] = disk
        draft = disk
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
        notes[idx] = makeNote(id: id, url: url, content: disk, mtime: mtime)
        saveStatus = "已同步外部修改 \(clockString(Date()))"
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
        // 程序化改 draft(切换笔记/恢复版本)也会触发 onChange:
        // 草稿与缓存一致时不进入保存流程,避免状态卡在「保存中…」
        guard let id = selectedId, draft != (contentCache[id] ?? "") else { return }
        saveTask?.cancel()
        saveStatus = "保存中…"
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.autosaveDelay)
            guard !Task.isCancelled else { return }
            self?.flushPendingSave()
        }
    }

    /// 立即把草稿写盘(取消尚未执行的定时任务)
    func flushPendingSave() {
        syncExternalEditsIfNeeded()
        saveTask?.cancel()
        saveTask = nil
        if let id = selectedId { saveNow(id: id) }
    }

    /// 外部编辑感知(供切回前台时调用)
    func syncExternalEdits() { syncExternalEditsIfNeeded() }

    func saveNow(id: String, forceSnapshot: Bool = false) {
        guard selectedId == id else { return }
        let content = draft
        let old = contentCache[id] ?? ""
        guard content != old else { return }
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        let url = notes[idx].url
        maybeSnapshot(id: id, old: old, new: content, force: forceSnapshot)
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            // 写盘失败:缓存不更新 → 下次键入/退出自动重试;磁盘保持旧内容
            saveStatus = "保存失败:\(error.localizedDescription)"
            if !didAlertSaveFailure && showsSaveFailureAlert {
                didAlertSaveFailure = true
                let alert = NSAlert()
                alert.messageText = "笔记未能保存"
                alert.informativeText = "写入「\(url.lastPathComponent)」失败(\(error.localizedDescription))。\n内容仍在编辑器里,稍后会自动重试;请检查磁盘空间或文稿夹权限。"
                alert.runModal()
            }
            return
        }
        didAlertSaveFailure = false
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
        do {
            try FileManager.default.moveItem(at: notes[idx].url, to: url)
        } catch {
            // 改名失败:保持旧文件名与旧 id,避免状态与磁盘分裂出重复笔记
            saveStatus = "重命名失败,保持原文件名"
            return
        }
        contentCache[target] = contentCache[id]
        contentCache.removeValue(forKey: id)
        notes[idx].id = target
        notes[idx].url = url
        // 置顶 id 跟随改名
        if pinnedIds.remove(id) != nil { pinnedIds.insert(target); savePins() }
        if selectedId == id { selectedId = target }
        defaults.set(target, forKey: "shanji.lastSelected")
    }

    // MARK: 快照 / 历史

    private func historyFiles(id: String) -> [URL] {
        let dir = historyFolder.appendingPathComponent(id, isDirectory: true)
        return ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "md" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func maybeSnapshot(id: String, old: String, new: String, force: Bool = false) {
        guard !old.isEmpty else { return }
        let dir = historyFolder.appendingPathComponent(id, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let existing = historyFiles(id: id)
        let now = Date()
        // 小改动 5 分钟一份;大改动实时一份;force(如恢复版本前)无条件存档
        if !force,
           let lastURL = existing.last,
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
            // 文件名时间戳(UTC)才是权威:mtime 在备份/Git 恢复后会变
            let stem = url.deletingPathExtension().lastPathComponent
            let d = Self.dateFromStamp(stem)
                ?? (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                ?? Date()
            return HistoryEntry(date: d, content: c)
        }
    }

    /// 恢复历史版本:无论启发式如何,当前内容都会先强制存为一版(对话承诺)
    func restore(_ entry: HistoryEntry) {
        guard let id = selectedId else { return }
        draft = entry.content
        saveNow(id: id, forceSnapshot: true)
    }

    static func filenameStamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")   // 文件名用 UTC,跨时区/夏令时序不变
        f.dateFormat = "yyyy-MM-dd-HH-mm-ss-SSS"
        return f.string(from: d)
    }

    static func dateFromStamp(_ name: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd-HH-mm-ss-SSS"
        return f.date(from: name)
    }

    // MARK: 删除 / 欢迎笔记

    /// 移到废纸篓(可在 Finder 找回);废纸篓失败时不删任何东西,历史跟随正文一起进废纸篓
    func deleteSelected() {
        flushPendingSave()
        guard let id = selectedId, let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        let url = notes[idx].url
        let trash: (URL) throws -> Void = trashHandler ?? { u in
            try FileManager.default.trashItem(at: u, resultingItemURL: nil)
        }
        do {
            try trash(url)
        } catch {
            saveStatus = "删除失败:\(error.localizedDescription)"
            return
        }
        // 正文已进废纸篓 → 历史快照目录跟进(都走废纸篓,保持「可找回」承诺)
        try? trash(historyFolder.appendingPathComponent(id, isDirectory: true))
        contentCache.removeValue(forKey: id)
        notes.remove(at: idx)
        if pinnedIds.remove(id) != nil { savePins() }
        selectedId = nil
        select(notes.first?.id)
        validateTagFilter()
    }

    private func seedWelcomeIfNeeded() {
        // 用目录内 .seeded 标记而不是「没有 .md」判断:
        // 用户删光笔记后,下次启动不应再生成欢迎笔记
        let marker = folder.appendingPathComponent(".seeded")
        let hasMd = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .contains { $0.pathExtension == "md" }
        guard !hasMd, !FileManager.default.fileExists(atPath: marker.path) else {
            try? Data().write(to: marker)   // 已有笔记也补写标记
            return
        }
        let welcome = """
        欢迎使用闪记

        打开即写,自动保存。每条笔记就是这个文件夹里的一个 .md 文件,数据完全属于你。

        小技巧:
        · 第一行会自动作为标题,也会成为文件名
        · 正文里输入 ＃井号+标签名 即可归类,支持中文
        · ⌘N 新建 · ⌘F 搜索 · ⌘S 立即保存
        · 编辑器右上角「时钟」可查看并恢复最近 20 份快照
        · 删除的笔记进了废纸篓,可以找回

        删掉这条,从空白开始。
        """
        try? welcome.write(to: folder.appendingPathComponent("欢迎使用闪记.md"), atomically: true, encoding: .utf8)
        try? Data().write(to: marker)
        loadAll()
    }
}

