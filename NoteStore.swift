// 闪记 — 数据层
// 每条笔记 = 文件夹里的一个 .md 文件；.shanji.json 将稳定 noteId 映射到 file。
// 历史快照始终在 .history/<noteId>/ 下，应用内重命名不改变 noteId。
// 设计原则(来自竞品调研):数据可迁出、标签扁平、搜索优先、零配置。

import Foundation
import AppKit
import Darwin

// MARK: - 纯文本工具

/// 从正文提取标签(去重,保持出现顺序)。和编辑器的高亮是同一套规则(MarkdownParser.tags):
/// 行内代码、链接、围栏代码块里的井号词都不算——侧栏里列出来的标签,编辑器里一定点得动
func extractTags(from text: String) -> [String] {
    guard text.contains("#") else { return [] }
    return MarkdownParser.tags(in: MarkdownParser.maskingFencedCode(text))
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

/// 剥离单行里的 Markdown 语法标记(用于侧栏摘要,不改原文)
func stripMarkdownForPreview(_ line: String) -> String {
    var s = line.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("```") || s.hasPrefix("~~~") { return "" }
    // 清单前缀换成直观的方框
    if let r = s.range(of: #"^[-*+][ \t]+\[[xX]\][ \t]+"#, options: .regularExpression) {
        s.replaceSubrange(r, with: "☑ ")
    } else if let r = s.range(of: #"^[-*+][ \t]+\[ \][ \t]+"#, options: .regularExpression) {
        s.replaceSubrange(r, with: "☐ ")
    } else if let r = s.range(of: #"^(?:#{1,6}[ \t]+|>[ \t]?|[-*+][ \t]+)"#, options: .regularExpression) {
        s.removeSubrange(r)
    }
    // ![说明](路径) → [图片]
    s = s.replacingOccurrences(of: #"!\[([^\[\]]*)\]\([^()\s]+(?:\s+"[^"]*")?\)"#, with: "[图片]", options: .regularExpression)
    // [文字](链接) → 文字
    s = s.replacingOccurrences(of: #"\[([^\[\]]+)\]\([^()\s]+(?:\s+"[^"]*")?\)"#, with: "$1", options: .regularExpression)
    // 行内代码 / 加粗 / 斜体 / 删除线标记
    s = s.replacingOccurrences(of: #"`([^`]+)`"#, with: "$1", options: .regularExpression)
    s = s.replacingOccurrences(of: #"(\*\*|__|~~)(?=\S)(.+?)(?<=\S)\1"#, with: "$2", options: .regularExpression)
    s = s.replacingOccurrences(of: #"(?<![A-Za-z0-9_*])(\*|_)(?=\S)(.+?)(?<=\S)\1(?![A-Za-z0-9_*])"#, with: "$2", options: .regularExpression)
    return s.trimmingCharacters(in: .whitespaces)
}

/// 侧栏标题去冗余:当列表下方已独立展示 #标签 时,去掉标题末尾附带的纯标签
func displayTitle(_ title: String, hasTags: Bool) -> String {
    guard hasTags else { return title }
    let trimmed = title.replacingOccurrences(of: #"(?:\s+#[\p{L}\p{N}_-]{1,32})+\s*$"#, with: "", options: .regularExpression)
        .trimmingCharacters(in: .whitespaces)
    return trimmed.isEmpty ? title : trimmed
}

/// 第二行非空文本(列表预览,自动剥离 Markdown 语法)
func previewLine(_ text: String) -> String {
    var found = 0
    for line in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
        let t = line.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty {
            found += 1
            if found >= 2 {
                let cleaned = stripMarkdownForPreview(t)
                if !cleaned.isEmpty { return cleaned }
            }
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

// MARK: - 搜索匹配

/// 搜索用的折叠:转小写并规范成 NFC。两边都过这一道之后,普通字符的字节序列相等就等价于按字符比较相等。
/// İ(U+0130)先换成 i:按完整规则它小写成「i + 上面的点」两个字素,搜 istanbul 会找不到「İstanbul」
func folded(_ s: String) -> String {
    var t = s
    // 先用一次快速的字节查找判断有没有,绝大多数文本到这一步就完了
    if t.utf8.contains(0xC4) { t = t.replacingOccurrences(of: "\u{0130}", with: "i") }
    return t.lowercased().precomposedStringWithCanonicalMapping
}

/// 查询词是否只由「自成一字」的字符组成:西文、数字、通用标点、中日韩文字与全角符号。
/// 这类查询词在 NFC 文本里按字节命中,与按字符比较的 contains 结论相同
private func isSelfContainedNeedle(_ needle: String) -> Bool {
    for scalar in needle.unicodeScalars {
        switch scalar.value {
        case 0x20...0x7E, 0x2000...0x200B, 0x200E...0x206F,   // 西文、通用标点(不含零宽连接符)
             0x3000...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, // 中日韩符号、假名、汉字
             0xAC00...0xD7AF, 0xF900...0xFAFF,                  // 谚文音节、兼容汉字
             0xFF01...0xFFE6:                                   // 全角标点与字母
            continue
        default:
            return false
        }
    }
    return !needle.isEmpty
}

/// 在 NFC 的小写文本里找查询词(两边都经过 folded)。普通查询词直接比字节:Swift 的 contains 要逐个
/// 字素簇走完整篇正文,几千篇笔记时每敲一键十几毫秒。其它查询词(带附加符号、表情等)退回 contains。
/// 有一处和 contains 不同,是有意的:字节命中不管字素簇的边界,正文里自带组合符的字符(键帽 1️⃣、
/// 带附加符号的字母)也能被单独搜到——屏幕上看得见的字就搜得到
func search(_ text: String, contains needle: String) -> Bool {
    guard !isSelfContainedNeedle(needle) else {
        var text = text, needle = needle
        return needle.withUTF8 { n in
            text.withUTF8 { t in
                guard let first = n.first, let base = t.baseAddress, n.count <= t.count else { return n.isEmpty }
                var start = 0
                let last = t.count - n.count
                while start <= last {
                    guard let hit = memchr(base + start, Int32(first), last + 1 - start) else { return false }
                    if n.count == 1 || memcmp(hit, n.baseAddress!, n.count) == 0 { return true }
                    start = UnsafeRawPointer(hit) - UnsafeRawPointer(base) + 1
                }
                return false
            }
        }
    }
    return text.contains(needle)
}

// MARK: - 日期格式(静态复用,避免高频实例化开销)

private let fullDateFormatterStore: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy年M月d日 HH:mm:ss"
    return f
}()

private let clockFormatterStore: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm"
    return f
}()

private let stampFormatterStore: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "UTC")   // 文件名用 UTC,跨时区/夏令时序不变
    f.dateFormat = "yyyy-MM-dd-HH-mm-ss-SSS"
    return f
}()

func formatFullDate(_ d: Date) -> String { fullDateFormatterStore.string(from: d) }
func clockString(_ d: Date) -> String { clockFormatterStore.string(from: d) }

// MARK: - 数据模型

struct Note: Identifiable, Hashable {
    var id: String          // 稳定 noteId；v0 暂时沿用文件名 stem，v1 与 file 解耦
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

struct HistoryEntry: Identifiable, Hashable {
    let id: String          // 快照文件名(不含 .md)
    let date: Date
    let content: String
}

/// 独立草稿状态:敲字时只通知编辑区和字数统计,避免侧栏列表在每次击键时整树重绘
@MainActor
final class DraftState: ObservableObject {
    @Published var text = ""
}

// MARK: - 存储

/// 每条笔记一个 .md 文件;版本快照最多 20 份/条。
@MainActor
final class NoteStore: ObservableObject {
    @Published var notes: [Note] = [] { didSet { notesRevision += 1 } }
    @Published var selectedId: String?
    /// 编辑器会话标识:仅在真正打开/切换笔记时递增,首次自动保存把「未命名」改名时不递增,
    /// 避免 SwiftUI 重建 NSTextView 导致光标跳回行首和撤销栈清空
    @Published private(set) var editorSessionID = 0
    @Published var query = "" { didSet { refreshDerivedState() } }
    @Published var tagFilter: String? { didSet { refreshDerivedState() } }
    @Published var saveStatus = ""
    /// 最近一次保存/恢复失败的完整文案。独立于 saveStatus:导出、备份等普通状态会改写 saveStatus,
    /// 但没存上的草稿警告不能跟着消失;只有成功保存、草稿另存或切换笔记才清除
    @Published private(set) var saveFailure: String?
    /// 笔记目录读不出来(权限被收回、磁盘没挂载、iCloud 目录异常)。不是 nil 时界面上不能显示成「还没有笔记」;
    /// 下一次读到目录(同步、重新读取、切换目录)时自动清除。不放进 saveStatus:那是一句会被下一次状态顶掉的话
    @Published private(set) var folderError: String?
    @Published private(set) var canSaveDraftCopy = false
    @Published private(set) var visibleNotes: [Note] = []
    @Published private(set) var allTags: [TagItem] = []

    /// 编辑区草稿(独立 ObservableObject,避免击键级侧栏重绘;store.draft 保持完全兼容)
    let draftState = DraftState()
    var draft: String {
        get { draftState.text }
        set { draftState.text = newValue }
    }

    @Published private(set) var folder: URL
    let defaults: UserDefaults
    /// 废纸篓可注入(测试避免动真实废纸篓);nil = 系统废纸篓
    var trashHandler: ((URL) throws -> Void)?
    /// 保存失败弹窗开关(测试环境关掉,避免模态框卡住无头进程)
    var showsSaveFailureAlert = true
    /// 测试可精确注入清单/置顶写失败；生产与未注入测试都使用 Swift 同目录原子替换。
    var metadataWriteHandler: ((Data, URL) throws -> Void)?
    private var historyFolder: URL { folder.appendingPathComponent(".history", isDirectory: true) }
    private var manifestURL: URL { folder.appendingPathComponent(".shanji.json") }
    private var vaultManifest: VaultManifest?
    private var manifestWriteBlocked = false
    private var contentCache: [String: String] = [:]
    private var fileMetaCache: [String: (Date, UInt64)] = [:]
    /// 各篇正文的小写副本。搜索每敲一键都要匹配全部正文:逐篇 lowercased() 一次之后复用,
    /// 正文换了(缓存里已不是同一个值)才重算
    private var lowercaseBodies: [String: (source: String, lower: String)] = [:]
    private var lowercaseTitles: [String: (source: String, lower: String)] = [:]
    /// 上一次筛选时的查询词、标签筛选和笔记列表版本:用来判断这一次能不能只在上次的结果里再筛
    private var lastQuery = ""
    private var lastTagFilter: String?
    private var poolRevision = 0
    private var notesRevision = 0
    private var saveTask: Task<Void, Never>?
    private var syncDebounceTask: Task<Void, Never>?
    private var folderWatcher: DispatchSourceFileSystemObject?
    /// 后台定时比对(见 startChangePolling)。changePollInterval 测试时调短
    private var pollTask: Task<Void, Never>?
    private var pollSawReadableFolder = true
    var changePollInterval: TimeInterval = 3
    private var pinnedIds: Set<String> = []
    private var didAlertSaveFailure = false
    private var renameManifestFailure: String?

    static let customFolderKey = "shanji.customFolder"
    static let maxVersions = 20
    private static let snapshotInterval: TimeInterval = 300   // 小改动 5 分钟一份
    private static let snapshotBigChange = 300                // 大改动(字符差)实时一份
    private static let autosaveDelay: UInt64 = 350_000_000    // 350ms 防抖

    static var defaultFolder: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("闪记", isDirectory: true)
    }

    init(directory: URL? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let fm = FileManager.default
        if let d = directory {
            folder = d
        } else if let env = ProcessInfo.processInfo.environment["SHANJI_DIR"], !env.isEmpty {
            folder = URL(fileURLWithPath: env, isDirectory: true)
        } else if let savedPath = defaults.string(forKey: Self.customFolderKey), !savedPath.isEmpty {
            folder = URL(fileURLWithPath: savedPath, isDirectory: true)
        } else {
            folder = Self.defaultFolder
        }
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
        startFolderWatcher()
    }

    deinit {
        folderWatcher?.cancel()
        pollTask?.cancel()
    }

    /// 切换笔记目录(支持选到 iCloud Drive 目录实现零配置多机同步)
    @discardableResult
    func switchFolder(to newFolder: URL) -> Bool {
        let target = newFolder.standardizedFileURL
        guard target != folder.standardizedFileURL else { return true }
        guard flushPendingSave() else { return false }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            try fm.createDirectory(at: target.appendingPathComponent(".history", isDirectory: true), withIntermediateDirectories: true)
        } catch {
            saveStatus = "切换目录失败：\(error.localizedDescription)"
            return false
        }
        // 目录建得出来也要读得进去:只有写权限的目录列不出文件,切过去看到的就是一片空白。先真的列一次
        do {
            let files = try listNoteFiles(in: target)
            var manifest = try readManifest(in: target)
            _ = try manifest.locate(files: files)
        } catch {
            saveStatus = "切换目录失败：\(error.localizedDescription)"
            return false
        }
        let wasPolling = pollTask != nil
        stopChangePolling()
        folderWatcher?.cancel()
        folderWatcher = nil
        syncDebounceTask?.cancel()
        folder = target
        defaults.set(target.path, forKey: Self.customFolderKey)
        pinnedIds = []
        vaultManifest = nil
        manifestWriteBlocked = false
        query = ""
        tagFilter = nil
        loadPins()
        loadAll()
        openNote(notes.first?.id)
        startFolderWatcher()
        pollSawReadableFolder = true
        if wasPolling { startChangePolling() }
        saveStatus = "已切换笔记目录"
        return true
    }

    /// 保存粘贴的图片到笔记目录的 .assets/ 下,返回纯 Markdown 相对路径
    func saveImageAsset(_ pngData: Data) -> String? {
        let fm = FileManager.default
        let assetsDir = folder.appendingPathComponent(".assets", isDirectory: true)
        do {
            try fm.createDirectory(at: assetsDir, withIntermediateDirectories: true)
            var stamp = Date()
            var name = "img-\(Self.filenameStamp(stamp)).png"
            var url = assetsDir.appendingPathComponent(name)
            while fm.fileExists(atPath: url.path) {
                stamp = stamp.addingTimeInterval(0.001)
                name = "img-\(Self.filenameStamp(stamp)).png"
                url = assetsDir.appendingPathComponent(name)
            }
            try pngData.write(to: url, options: .withoutOverwriting)
            return ".assets/\(name)"
        } catch {
            saveStatus = "保存图片失败：\(error.localizedDescription)"
            return nil
        }
    }

    /// 解析笔记内的相对附件路径(严格限制在当前笔记目录内,防止路径穿越)
    func resolveAssetURL(_ relativePath: String) -> URL? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("://"), !trimmed.hasPrefix("/") else { return nil }
        let base = folder.resolvingSymlinksInPath().standardizedFileURL
        let candidate = base.appendingPathComponent(trimmed).resolvingSymlinksInPath().standardizedFileURL
        guard candidate.path.hasPrefix(base.path + "/") else { return nil }
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    /// 监听笔记目录文件系统变动(iCloud / Syncthing / 外部编辑器增删改实时生效)
    private func startFolderWatcher() {
        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncDebounceTask?.cancel()
                self.syncDebounceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard !Task.isCancelled else { return }
                    self?.syncExternalEdits()
                }
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        folderWatcher = source
    }

    // MARK: 外部原地覆盖写的同步

    /// 目录监听只对新建、删除、改名、「写临时文件再替换」有反应;别的工具原地覆盖写(重定向、追加)要靠这里。
    /// 应用在前台时每隔几秒在后台比对一次各篇的修改时间和大小,和上次读到的不一样才回主线程同步一次:
    /// 没改动的时候主线程不读盘。目录读不出来时只同步一次(同步会保留列表并说明原因),不反复触发
    func startChangePolling() {
        guard pollTask == nil else { return }
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64((self?.changePollInterval ?? 3) * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                await self.pollExternalChanges()
            }
        }
    }

    func stopChangePolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func pollExternalChanges() async {
        let target = folder
        let known = knownFileMeta()
        let result = await Task.detached(priority: .utility) { Self.diskDiffers(folder: target, known: known) }.value
        // 读完盘再看一眼:等结果期间切到了后台(定时比对已经停掉)或切换了目录,这次结果就不应用了。
        // 切回前台时会先整体同步一次,不会漏掉改动
        guard !Task.isCancelled, target == folder else { return }
        guard let differs = result else {
            if pollSawReadableFolder {
                pollSawReadableFolder = false
                syncExternalEdits()
            }
            return
        }
        let backToReadable = !pollSawReadableFolder
        pollSawReadableFolder = true
        // 还处在「目录读不了」的状态(不管是比对发现的,还是启动、切回前台时留下的),恢复后整体重读:
        // 光靠同步只会把列表填上,编辑区还是空的
        if backToReadable || folderError != nil {
            reloadNotes()
        } else if differs {
            syncExternalEdits()
        }
    }

    /// 各篇笔记上次读到的修改时间与大小。只算列表里的笔记:改名、删除留在缓存里的旧条目磁盘上已经没有,算进去会每次都判成「有变化」
    func knownFileMeta() -> [String: (Date, UInt64)] {
        var known: [String: (Date, UInt64)] = [:]
        known.reserveCapacity(notes.count)
        for note in notes {
            // 后台比对只关心文件增删改；file 与 noteId 解耦后统一用文件名做这个短生命周期索引。
            if let meta = fileMetaCache[note.id] { known[note.url.lastPathComponent] = meta }
        }
        return known
    }

    /// 磁盘上各篇的修改时间与大小,取法和 fileMeta 一致。目录读不出来返回 nil
    nonisolated static func diskMeta(in folder: URL) -> [String: (Date, UInt64)]? {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])
        } catch {
            return nil
        }
        var meta: [String: (Date, UInt64)] = [:]
        meta.reserveCapacity(files.count)
        for url in files where url.pathExtension == "md" {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let mtime = values.contentModificationDate else { continue }
            meta[url.lastPathComponent] = (mtime, UInt64(max(0, values.fileSize ?? 0)))
        }
        return meta
    }

    /// 磁盘上的笔记和上次读到的是否有出入(新增、删除、改过都算)。目录读不出来返回 nil,和「没有变化」区分开
    nonisolated static func diskDiffers(folder: URL, known: [String: (Date, UInt64)]) -> Bool? {
        guard let disk = diskMeta(in: folder) else { return nil }
        if disk.count != known.count { return true }
        return disk.contains { id, meta in
            known[id].map { $0.0 != meta.0 || $0.1 != meta.1 } ?? true
        }
    }

    // MARK: 置顶(.pins.json 与笔记同目录,纯文本可迁出)

    private var pinsURL: URL { folder.appendingPathComponent(".pins.json") }

    func readManifest(in folder: URL) throws -> VaultManifest {
        let url = folder.appendingPathComponent(".shanji.json")
        let data = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : nil
        return try VaultManifest(data: data)
    }

    private func writeMetadataAtomically(_ data: Data, to url: URL) throws {
        if let metadataWriteHandler { try metadataWriteHandler(data, url) }
        else { try data.write(to: url, options: .atomic) }
    }

    func writeVaultManifest() throws {
        guard !manifestWriteBlocked else { throw VaultFormatError.invalid("清单不可写，已停止 v0 降级覆盖") }
        guard var manifest = vaultManifest else { throw VaultFormatError.invalid("Vault 清单尚未读取") }
        let data = try manifest.serialized()
        try writeMetadataAtomically(data, to: manifestURL)
        manifest.markSaved()
        vaultManifest = manifest
    }

    private func loadPins() {
        if let data = try? Data(contentsOf: pinsURL),
           let arr = try? JSONDecoder().decode([String].self, from: data) {
            pinnedIds = Set(arr.filter { VaultManifest.validId($0) })
        }
    }

    @discardableResult
    private func savePins() -> Bool {
        let arr = Array(pinnedIds).sorted()
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted]
            var data = try encoder.encode(arr)
            data.append(0x0A)
            try writeMetadataAtomically(data, to: pinsURL)
            return true
        } catch {
            saveStatus = "置顶保存失败：\(error.localizedDescription)"
            return false
        }
    }

    func isPinned(_ id: String) -> Bool { pinnedIds.contains(id) }

    func togglePin(_ id: String) {
        guard notes.contains(where: { $0.id == id }) else { return }
        guard vaultManifest != nil, !manifestWriteBlocked else { saveStatus = "置顶保存失败：Vault 清单不可用"; return }
        let wasPinned = pinnedIds.contains(id)
        if wasPinned { pinnedIds.remove(id) } else { pinnedIds.insert(id) }
        // 首次置顶也是一次按需元数据迁移：先固定 noteId，再原子写 pins。
        do {
            if vaultManifest?.formatVersion == 0 || vaultManifest?.needsWrite == true { try writeVaultManifest() }
        } catch {
            if wasPinned { pinnedIds.insert(id) } else { pinnedIds.remove(id) }
            saveStatus = "置顶保存失败：\(error.localizedDescription)"
            sortNotes()
            return
        }
        guard savePins() else {
            if wasPinned { pinnedIds.insert(id) } else { pinnedIds.remove(id) }
            sortNotes()
            return
        }
        sortNotes()
    }

    /// flomo 式随机回顾:跳到另一条随机笔记(只有一条时选它自己)
    @discardableResult
    func reviewRandom() -> String? {
        let pool = notes.filter { $0.id != selectedId }
        guard let pick = pool.randomElement() ?? notes.first else { return nil }
        return select(pick.id) ? pick.id : nil
    }

    /// 后台备份笔记目录。先在目标卷生成 ZIP，再原子替换旧备份。
    func exportBackup(to destination: URL, completion: @escaping (Bool) -> Void) {
        let source = folder
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = Self.exportBackupSync(from: source, to: destination)
            DispatchQueue.main.async { completion(ok) }
        }
    }

    func exportBackupSync(to destination: URL) -> Bool {
        Self.exportBackupSync(from: folder, to: destination)
    }

    nonisolated static func exportBackupSync(from sourceFolder: URL, to destination: URL) -> Bool {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("shanji-backup-\(UUID())", isDirectory: true)
        let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath()
        let finalURL = parent.appendingPathComponent(destination.lastPathComponent)
        let output = parent.appendingPathComponent(".shanji-backup-\(UUID()).zip")
        defer {
            try? fm.removeItem(at: staging)
            try? fm.removeItem(at: output)
        }
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let excluded = Set([staging, finalURL].map { $0.resolvingSymlinksInPath().standardizedFileURL.path })
            try stageBackup(from: sourceFolder.resolvingSymlinksInPath(), to: staging, excluding: excluded)
            try fm.createDirectory(at: parent, withIntermediateDirectories: true)
            let zip = Process()
            zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            zip.arguments = ["-r", "-q", "-y", output.path, "."]
            zip.currentDirectoryURL = staging
            try zip.run()
            zip.waitUntilExit()
            return zip.terminationStatus == 0 && rename(output.path, finalURL.path) == 0
        } catch {
            return false
        }
    }

    nonisolated private static func stageBackup(from source: URL, to target: URL, excluding paths: Set<String>) throws {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        for url in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: Array(keys)) {
            let name = url.lastPathComponent
            let values = try url.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true else { continue }
            if paths.contains(url.resolvingSymlinksInPath().standardizedFileURL.path) { continue }
            if url.pathExtension.lowercased() == "zip",
               name.hasPrefix("闪记备份-") || name.hasPrefix(".shanji-backup-") { continue }
            // 同步状态是设备本地的游标和哈希，换一台机器/换一个库就没意义了；Token 不在这个文件里，但也不该随备份扩散
            if name == ".shanji-sync.json" { continue }
            let copy = target.appendingPathComponent(name)
            if values.isDirectory == true {
                try fm.createDirectory(at: copy, withIntermediateDirectories: false)
                try stageBackup(from: url, to: copy, excluding: paths)
            } else if values.isRegularFile == true {
                try fm.copyItem(at: url, to: copy)
            }
        }
    }

    // MARK: 读取

    /// 笔记目录下的 .md 文件。读不到目录时抛错——调用方不能把它当成「没有笔记」
    func listNoteFiles(in folder: URL) throws -> [URL] {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])
        return files.filter { $0.pathExtension == "md" }
    }

    /// 重新读一遍目录(目录读不了的时候界面上的「重新读取」与目录恢复可读后的自动重载)。
    /// 走增量同步而非 loadAll() 全清缓存:当前有未保存草稿时保留草稿和外部冲突基线(contentCache),
    /// 不会因为期间笔记被外部删改而把草稿静默抹掉或绕过冲突检查;编辑区为空时再选中首篇
    func reloadNotes() {
        if pinnedIds.isEmpty { loadPins() }
        syncExternalEdits()
        guard folderError == nil else { return }
        if selectedId == nil {
            openNote(notes.first?.id)
        } else if !isCurrentNoteEditable, let id = selectedId, let note = currentNote,
                  (try? readNoteFile(note.url)) != nil {
            openNote(id)
        }
    }

    func loadAll() {
        let mdFiles: [URL]
        let diskURLs: [String: URL]
        do {
            mdFiles = try listNoteFiles(in: folder)
            var manifest = try readManifest(in: folder)
            diskURLs = try manifest.locate(files: mdFiles)
            vaultManifest = manifest
            manifestWriteBlocked = false
        } catch {
            // 目录或清单读不到时保持旧列表；尤其不能把高版本/坏清单当 v0 后覆盖。
            vaultManifest = nil
            manifestWriteBlocked = true
            folderError = "读取笔记目录失败：\(error.localizedDescription)"
            return
        }
        folderError = nil
        var list: [Note] = []
        contentCache = [:]
        fileMetaCache = [:]
        lowercaseBodies = [:]
        lowercaseTitles = [:]
        lastQuery = ""
        list.reserveCapacity(mdFiles.count)
        let idsByURL = Dictionary(uniqueKeysWithValues: diskURLs.map { ($0.value, $0.key) })
        // macOS 只自动读取 .md；清单里的 .txt 会保留，但不会在本端展示或改写。
        readAsBatch(mdFiles) { coordinator, url in
            guard let id = idsByURL[url] else { return }
            let content = try? readNoteFile(url, coordinator: coordinator)
            contentCache[id] = content
            let meta = fileMeta(url)
            if let meta { fileMetaCache[id] = meta }
            list.append(makeNote(id: id, url: url, content: content, mtime: meta?.0))
        }
        notes = list
        sortNotes()
        validateTagFilter()
        prewarmSearchIndex()
    }

    /// 成批读文件:先用 prepare 把整批登记上,再在里面逐个 coordinate。
    /// 单独的 coordinate 每次都要和系统协调一次(实测每篇约 0.58 毫秒,1000 篇就是 0.6 秒,而且全在首帧之前),
    /// 批量访问的协调语义不变,每篇降到 0.07 毫秒。prepare 失败时退回逐个 coordinate
    private func readAsBatch(_ urls: [URL], _ body: (NSFileCoordinator, URL) -> Void) {
        guard !urls.isEmpty else { return }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var failure: NSError?
        var ran = false
        coordinator.prepare(forReadingItemsAt: urls, options: [.withoutChanges],
                            writingItemsAt: [], options: [], error: &failure) { _ in
            ran = true
            for url in urls { body(coordinator, url) }
        }
        if !ran { for url in urls { body(coordinator, url) } }
    }

    /// 启动后在后台把各篇正文、标题的小写副本先算好。不算的话,第一次搜索的那一下按键要在主线程上
    /// 把全部正文折叠一遍(3000 篇约 60 毫秒)。期间正文变了的笔记跳过,留给用时再算
    private func prewarmSearchIndex() {
        let bodies = contentCache
        let titles = notes.map { (id: $0.id, title: $0.title) }
        guard !bodies.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            let foldedBodies = bodies.mapValues(folded)
            let foldedTitles = titles.map { (id: $0.id, source: $0.title, lower: folded($0.title)) }
            guard let strongSelf = self else { return }
            await MainActor.run {
                for (id, lower) in foldedBodies where strongSelf.contentCache[id] == bodies[id] && strongSelf.lowercaseBodies[id] == nil {
                    strongSelf.lowercaseBodies[id] = (bodies[id] ?? "", lower)
                }
                for item in foldedTitles where strongSelf.lowercaseTitles[item.id] == nil {
                    strongSelf.lowercaseTitles[item.id] = (item.source, item.lower)
                }
            }
        }
    }

    /// 修改时间与大小。列目录时预取过这两个值的 URL(loadAll / syncExternalEdits)直接命中
    /// URL 上的缓存,不再逐个 stat;其它来源的 URL 现取
    private func fileMeta(_ url: URL) -> (Date, UInt64)? {
        if let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
           let mtime = values.contentModificationDate {
            return (mtime, UInt64(max(0, values.fileSize ?? 0)))
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let mtime = attrs[.modificationDate] as? Date else { return nil }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        return (mtime, size)
    }

    /// coordinator:成批读的时候传 prepare 用的那一个。嵌套的 coordinate 必须用同一个实例才快
    /// (换一个新实例就退回每篇一次完整协调,实测 0.6 毫秒)
    func readNoteFile(_ url: URL, coordinator: NSFileCoordinator? = nil) throws -> String {
        var coordError: NSError?
        var readResult: Result<String, Error>?
        let coordinator = coordinator ?? NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordError) { coordURL in
            readResult = Result {
                let attributes = try FileManager.default.attributesOfItem(atPath: coordURL.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular else {
                    throw CocoaError(.fileReadUnsupportedScheme)
                }
                return normalizeLineEndings(try String(contentsOf: coordURL, encoding: .utf8))
            }
        }
        if let readResult { return try readResult.get() }
        throw coordError ?? CocoaError(.fileReadUnknown)
    }

    func writeNoteFile(_ content: String, to url: URL) throws {
        var coordError: NSError?
        var writeError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordError) { coordURL in
            do {
                try content.write(to: coordURL, atomically: true, encoding: .utf8)
            } catch {
                writeError = error
            }
        }
        if let writeError { throw writeError }
        if let coordError { throw coordError }
    }

    /// mtime 由调用方给(列目录时已经取到)就不再 stat 一次
    private func makeNote(id: String, url: URL, content: String?, mtime: Date? = nil) -> Note {
        let text = content ?? ""
        let title = firstNonEmptyLine(text)
        let date = mtime ?? (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? Date()
        return Note(id: id,
                    url: url,
                    title: content == nil ? url.deletingPathExtension().lastPathComponent : (title.isEmpty ? "新笔记" : title),
                    preview: previewLine(text),
                    tags: extractTags(from: text),
                    updatedAt: date,
                    charCount: text.count)
    }

    var currentNote: Note? { notes.first { $0.id == selectedId } }
    var isCurrentNoteEditable: Bool { selectedId.flatMap { contentCache[$0] } != nil }

    /// 是否已经有这个标题的笔记(不分大小写)。快速跳转据此决定还要不要提供「新建」:得看全部笔记,
    /// 只在候选的前几条里找的话,同名笔记排在后面就会建出「标题-2」。走标题的小写副本,几千篇也只是一次查表
    func hasNote(titled title: String) -> Bool {
        let q = folded(title.trimmingCharacters(in: .whitespacesAndNewlines))
        return !q.isEmpty && notes.contains { lowercaseTitle($0.title, of: $0.id) == q }
    }

    /// 快速跳转(⌘K)的候选:与侧栏搜索同一套 folded/search 语义(大小写、İ 等折叠一致,
    /// 不再和 hasNote(titled:) 各用一套)。精确同名的笔记提到最前再截断——它修改时间旧、
    /// 排在候选之外时,回车也不该跳到一条模糊匹配的笔记上
    func quickMatches(_ keyword: String, limit: Int = 12) -> [Note] {
        let q = folded(keyword.trimmingCharacters(in: .whitespacesAndNewlines))
        if q.isEmpty { return Array(notes.prefix(limit)) }
        let hits = notes.filter { n in
            if search(lowercaseTitle(n.title, of: n.id), contains: q) { return true }
            if !n.preview.isEmpty, search(folded(n.preview), contains: q) { return true }
            return n.tags.contains { search(folded($0), contains: q) }
        }
        let exact = hits.filter { lowercaseTitle($0.title, of: $0.id) == q }
        let rest = hits.filter { lowercaseTitle($0.title, of: $0.id) != q }
        return Array((exact + rest).prefix(limit))
    }

    /// 缓存派生的可见列表与标签统计:仅在笔记列表/筛选/搜索/置顶变动时重算,敲字零开销
    private func refreshDerivedState() {
        var counts: [String: Int] = [:]
        for n in notes { for t in n.tags { counts[t, default: 0] += 1 } }
        let newTags = counts
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .map { TagItem(tag: $0.key, count: $0.value) }
        if newTags != allTags { allTags = newTags }

        let q = folded(query.trimmingCharacters(in: .whitespaces))
        // 继续在上一个查询词后面敲字时(新词以上一个为前缀),只在上次的结果里再筛:
        // 能匹配更长查询词的笔记一定也在上次的结果里。前提是笔记列表和标签筛选都没变
        let narrow = !q.isEmpty && q != lastQuery && q.hasPrefix(lastQuery)
            && tagFilter == lastTagFilter && poolRevision == notesRevision
        let pool = narrow ? visibleNotes : notes
        let filtered = pool.filter { n in
            if let t = tagFilter, !n.tags.contains(t) { return false }
            if !q.isEmpty {
                let inTitle = search(lowercaseTitle(n.title, of: n.id), contains: q)
                let inBody = search(lowercaseBody(of: n.id), contains: q)
                if !inTitle && !inBody { return false }
            }
            return true
        }
        if filtered != visibleNotes { visibleNotes = filtered }
        lastQuery = q
        lastTagFilter = tagFilter
        poolRevision = notesRevision
        // 笔记被删后清掉它留下的小写副本(平时两者数量相等,这一步直接跳过)
        if lowercaseBodies.count > contentCache.count {
            lowercaseBodies = lowercaseBodies.filter { contentCache[$0.key] != nil }
        }
        if lowercaseTitles.count > notes.count {
            let alive = Set(notes.map(\.id))
            lowercaseTitles = lowercaseTitles.filter { alive.contains($0.key) }
        }
    }

    /// 正文的小写副本(见 lowercaseBodies)。每敲一键都要匹配全部正文,逐篇 lowercased() 太贵。
    /// 顺手规范成 NFC:之后 search 可以直接比字节
    private func lowercaseBody(of id: String) -> String {
        let source = contentCache[id] ?? ""
        if let cached = lowercaseBodies[id], cached.source == source { return cached.lower }
        let lower = folded(source)
        lowercaseBodies[id] = (source, lower)
        return lower
    }

    private func lowercaseTitle(_ title: String, of id: String) -> String {
        if let cached = lowercaseTitles[id], cached.source == title { return cached.lower }
        let lower = folded(title)
        lowercaseTitles[id] = (title, lower)
        return lower
    }

    // MARK: 选中 / 新建

    @discardableResult
    func select(_ id: String?) -> Bool {
        let previousId = selectedId
        // 保存前有没有待保存改动:选中项在 flush 后变了,只有真的保存过才可能是「未命名」改名;
        // 没改过字的话,那是同步发现当前笔记被外部删除而切换了选中项,不能按改名处理
        let hadDraftChanges = previousId.flatMap { contentCache[$0] }.map { draft != $0 } ?? false
        guard flushPendingSave() else { return false }
        if id == previousId, selectedId != previousId {
            if hadDraftChanges { return true } // 保存时重命名
            // 外部删除导致的选中项切换:目标还在就打开它,不在就保留同步选中的笔记
            if let id, notes.contains(where: { $0.id == id }) { openNote(id) }
            return true
        }
        openNote(id)
        return true
    }

    private func openNote(_ id: String?) {
        editorSessionID &+= 1
        selectedId = id
        canSaveDraftCopy = false
        saveFailure = nil
        didAlertSaveFailure = false
        guard let id, let note = currentNote else {
            selectedId = nil
            draft = ""
            saveStatus = ""
            defaults.removeObject(forKey: "shanji.lastSelected")
            return
        }
        let content = try? readNoteFile(note.url)
        draft = content ?? ""
        updateNote(id: id, url: note.url, content: content)
        saveStatus = content == nil ? "无法读取此笔记，请检查文件权限或 UTF-8 编码" : "已打开 · \(clockString(currentNote?.updatedAt ?? Date()))"
        defaults.set(id, forKey: "shanji.lastSelected")
    }

    private func updateNote(id: String, url: URL, content: String?) {
        let meta = fileMeta(url)
        let note = makeNote(id: id, url: url, content: content, mtime: meta?.0)
        contentCache[id] = content
        if let meta { fileMetaCache[id] = meta }
        if let index = notes.firstIndex(where: { $0.id == id }) {
            notes[index] = note
        } else {
            notes.append(note)
        }
        sortNotes()
        validateTagFilter()
    }

    /// 标签过滤的来源被删光时自动解除,避免列表空且无 chip 可点
    private func validateTagFilter() {
        if let t = tagFilter, !allTags.contains(where: { $0.tag == t }) {
            tagFilter = nil
        }
    }

    /// 同步外部修改：更新当前笔记(仅当本地无未保存草稿)，并感知目录内外部新增/删除/修改的 .md 文件
    func syncExternalEdits() {
        let currentId = selectedId
        let currentCached = currentId.flatMap { contentCache[$0] }
        let hasUnsavedDraft = currentId != nil && currentCached != nil && draft != currentCached

        let diskURLs: [String: URL]
        do {
            // 列目录时一并预取修改时间和大小；再从清单（或 v0 stem）恢复稳定 noteId。
            let mdFiles = try listNoteFiles(in: folder)
            var manifest = try readManifest(in: folder)
            diskURLs = try manifest.locate(files: mdFiles)
            vaultManifest = manifest
            manifestWriteBlocked = false
        } catch {
            // 读不到目录/清单不等于笔记都没了：保留界面和草稿，禁止按旧格式覆盖。
            vaultManifest = nil
            manifestWriteBlocked = true
            folderError = "读取笔记目录失败：\(error.localizedDescription)"
            return
        }
        if folderError != nil { folderError = nil }

        var listChanged = false
        var currentDeletedExternally = false

        // 1) 移除外部已删除的笔记(当前有未保存草稿的笔记保留，交给冲突保护)
        notes.removeAll { note in
            guard diskURLs[note.id] == nil else { return false }
            if note.id == currentId {
                if hasUnsavedDraft { return false }
                currentDeletedExternally = true
            }
            contentCache.removeValue(forKey: note.id)
            fileMetaCache.removeValue(forKey: note.id)
            lowercaseBodies.removeValue(forKey: note.id)
            listChanged = true
            return true
        }

        // 2) 吸收外部新增与非当前笔记的修改(mtime 或文件大小变化均触发刷新)
        //    先建一张 id → 下标 的表:逐个 notes.firstIndex 在几千篇时是平方级耗时
        var index: [String: Int] = [:]
        index.reserveCapacity(notes.count)
        for (i, note) in notes.enumerated() { index[note.id] = i }
        for (id, url) in diskURLs where id != currentId {
            let meta = fileMeta(url)
            if let idx = index[id] {
                let prev = fileMetaCache[id]
                let changed = notes[idx].url != url || (meta.map { m in prev.map { $0.0 != m.0 || $0.1 != m.1 } ?? true } ?? false)
                if changed {
                    let content = try? readNoteFile(url)
                    contentCache[id] = content
                    if let meta { fileMetaCache[id] = meta }
                    notes[idx] = makeNote(id: id, url: url, content: content, mtime: meta?.0)
                    listChanged = true
                }
            } else {
                let content = try? readNoteFile(url)
                contentCache[id] = content
                if let meta { fileMetaCache[id] = meta }
                notes.append(makeNote(id: id, url: url, content: content, mtime: meta?.0))
                listChanged = true
            }
        }

        // 3) 同步当前笔记的外部修改(本地无未保存草稿时)
        if let id = currentId, let url = diskURLs[id], !hasUnsavedDraft {
            if let idx = notes.firstIndex(where: { $0.id == id }), notes[idx].url != url { notes[idx].url = url }
            if let disk = try? readNoteFile(url) {
                if disk != currentCached {
                    draft = disk
                    updateNote(id: id, url: url, content: disk)
                    saveStatus = "已同步外部修改 \(clockString(Date()))"
                    listChanged = false // updateNote 已排序并校验标签
                } else if let meta = fileMeta(url) {
                    // 正文一致但 mtime/字节数变了(如 touch、元数据同步、CRLF↔LF):同步刷新缓存,避免定时比对每 3 秒重复触发
                    let prev = fileMetaCache[id]
                    if prev == nil || prev!.0 != meta.0 || prev!.1 != meta.1 {
                        fileMetaCache[id] = meta
                        if let idx = notes.firstIndex(where: { $0.id == id }), notes[idx].updatedAt != meta.0 {
                            notes[idx].updatedAt = meta.0
                            listChanged = true
                        }
                    }
                }
            } else if currentCached != nil {
                // 原本可读的当前笔记在磁盘上变得不可读:更新为不可编辑态并刷新元数据缓存
                draft = ""
                updateNote(id: id, url: url, content: nil)
                saveStatus = "无法读取此笔记，请检查文件权限或 UTF-8 编码"
                listChanged = false
            }
        }

        if listChanged {
            sortNotes()
            validateTagFilter()
        }
        if currentDeletedExternally {
            openNote(notes.first?.id)
        }
    }

    /// 新建只复用已成功读取且目前仍为空的文件
    @discardableResult
    func createNote() -> Bool {
        guard flushPendingSave() else { return false }
        for note in notes where contentCache[note.id] == "" {
            if (try? readNoteFile(note.url)) == "" {
                openNote(note.id)
                return true
            }
        }
        do {
            try createFile(content: "", base: "未命名")
            return true
        } catch {
            saveStatus = "新建失败：\(error.localizedDescription)"
            return false
        }
    }

    /// 带初始标题新建(供 ⌘K 快速跳转直接新建)
    @discardableResult
    func createNote(titled title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return createNote() }
        guard flushPendingSave() else { return false }
        do {
            try createFile(content: trimmed + "\n\n", base: slug(trimmed))
            return true
        } catch {
            saveStatus = "新建失败：\(error.localizedDescription)"
            return false
        }
    }

    /// 选择人类可读文件 stem；稳定 noteId 与此无关，也不占用同名历史目录。
    private func unusedId(basedOn base: String) -> String {
        let fm = FileManager.default
        var stem = base
        var suffix = 2
        func reserved(_ candidate: String) -> Bool {
            let file = candidate + ".md"
            return fm.fileExists(atPath: folder.appendingPathComponent(file).path)
                || vaultManifest?.records.contains(where: { $0.value["file"] as? String == file }) == true
        }
        while reserved(stem) {
            stem = "\(base)-\(suffix)"
            suffix += 1
        }
        return stem
    }

    private func createFile(content: String, base: String) throws {
        guard var manifest = vaultManifest, !manifestWriteBlocked else {
            throw VaultFormatError.invalid("Vault 清单不可用，拒绝在未读清单时新建")
        }
        let file = unusedId(basedOn: base) + ".md"
        let id = try VaultManifest.allocateId(used: Set(manifest.records.keys))
        let url = folder.appendingPathComponent(file)
        // 新正文使用 withoutOverwriting；先落正文，再原子写清单。
        try Data(content.utf8).write(to: url, options: .withoutOverwriting)
        let previous = manifest
        do {
            try manifest.register(id: id, file: file, createdAt: Int64(Date().timeIntervalSince1970 * 1000))
            vaultManifest = manifest
            try writeVaultManifest()
        } catch {
            vaultManifest = previous
            // 保留未登记正文供下次扫描恢复；无法可靠证明并发者没有改写，故不冒然删除。
            throw error
        }
        updateNote(id: id, url: url, content: content)
        openNote(id)
    }

    func saveDraftCopy() {
        guard canSaveDraftCopy else { return }
        do {
            let original = selectedId
            try createFile(content: draft, base: slug(firstNonEmptyLine(draft)) + "-草稿")
            if let note = notes.first(where: { $0.id == original }) {
                updateNote(id: note.id, url: note.url, content: try? readNoteFile(note.url))
            }
            saveStatus = "草稿已另存为新笔记"
        } catch {
            saveStatus = "另存失败：\(error.localizedDescription)"
        }
    }

    // MARK: 保存

    func scheduleSave() {
        guard let id = selectedId, let cached = contentCache[id] else { return }
        if draft == cached {
            if saveTask != nil || canSaveDraftCopy { flushPendingSave() }
            return
        }
        saveTask?.cancel()
        saveStatus = "保存中…"
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Self.autosaveDelay)
            guard !Task.isCancelled else { return }
            self?.flushPendingSave()
        }
    }

    /// 调用方可据此决定是否继续切换、删除或退出。
    /// syncExternal:没有待保存的改动时顺手做一次外部同步。删除时关掉它——同步可能因为「当前笔记被外部
    /// 删掉」而切换选中项,调用方接着按选中项做事就会做到另一条笔记上
    @discardableResult
    func flushPendingSave(syncExternal: Bool = true) -> Bool {
        let hadPendingSave = saveTask != nil
        saveTask?.cancel()
        saveTask = nil
        guard let id = selectedId, let cached = contentCache[id], draft != cached else {
            if hadPendingSave || canSaveDraftCopy {
                saveStatus = "已保存 \(clockString(Date()))"
                canSaveDraftCopy = false
                saveFailure = nil
                didAlertSaveFailure = false
            }
            if syncExternal { syncExternalEdits() }
            return true
        }
        return saveNow(id: id)
    }

    @discardableResult
    func saveNow(id: String) -> Bool {
        guard selectedId == id, let cached = contentCache[id] else { return false }
        guard draft != cached else { return true }
        return writeCurrentNote(draft, restoring: false)
    }

    private func writeCurrentNote(_ content: String, restoring: Bool) -> Bool {
        guard let note = currentNote, let old = contentCache[note.id] else { return false }
        guard vaultManifest != nil, !manifestWriteBlocked else {
            return reportSaveFailure("Vault 清单不可用，正文未写入", restoring: restoring)
        }
        guard let registeredFile = vaultManifest?.records[note.id]?["file"] as? String,
              registeredFile == note.url.lastPathComponent else {
            return reportSaveFailure("笔记的清单 ID 与文件映射已被外部改变，未覆盖正文", restoring: restoring)
        }
        var snapshotFailed = false
        do {
            if try readNoteFile(note.url) != old {
                return reportSaveFailure("磁盘上的笔记已被外部修改", restoring: restoring)
            }
            do {
                try maybeSnapshot(id: note.id, old: old, new: content, force: restoring)
                if restoring && draft != old {
                    try maybeSnapshot(id: note.id, old: draft, new: content, force: true)
                }
            } catch {
                if restoring { return reportSaveFailure("无法创建恢复前的快照。\(error.localizedDescription)", restoring: true) }
                snapshotFailed = true
            }
            if try readNoteFile(note.url) != old {
                return reportSaveFailure("磁盘上的笔记已被外部修改", restoring: restoring)
            }
            try writeNoteFile(content, to: note.url)
        } catch {
            return reportSaveFailure(error.localizedDescription, restoring: restoring)
        }
        contentCache[note.id] = content // renameIfNeeded 用最新正文推导人类可读文件名
        let renamed = renameIfNeeded(id: note.id)
        if let manifestFailure = renameManifestFailure {
            contentCache[note.id] = old
            if (try? readNoteFile(note.url)) == content { try? writeNoteFile(old, to: note.url) }
            return reportSaveFailure("重命名或清单更新失败：\(manifestFailure)", restoring: restoring)
        }
        if renamed, vaultManifest?.needsWrite == true {
            do {
                try writeVaultManifest()
            } catch {
                // 正文和清单不是一个事务：清单失败时尽力恢复旧正文，并保留内存草稿。
                contentCache[note.id] = old
                if (try? readNoteFile(note.url)) == content { try? writeNoteFile(old, to: note.url) }
                return reportSaveFailure("Vault 清单迁移失败：\(error.localizedDescription)", restoring: restoring)
            }
        }
        didAlertSaveFailure = false
        canSaveDraftCopy = false
        saveFailure = nil
        if draft != content { draft = content }
        if let saved = currentNote {
            updateNote(id: saved.id, url: saved.url, content: content)
        }
        saveStatus = restoring ? "已恢复 \(clockString(Date()))" : "已保存 \(clockString(Date()))"
        if !renamed { saveStatus += " · 重命名失败" }
        if snapshotFailed { saveStatus += " · 未能保存历史快照" }
        return true
    }

    /// 横幅上的「知道了」:没有没存上的草稿时才清得掉保存/恢复失败的警告。
    /// 有草稿时横幅不让关(见 statusBannerActions),这里也不清,免得警告被别的入口顺手抹掉
    func dismissStatusAlert() {
        guard !canSaveDraftCopy else { return }
        saveFailure = nil
        saveStatus = ""
    }

    private func reportSaveFailure(_ reason: String, restoring: Bool) -> Bool {
        let action = restoring ? "恢复" : "保存"
        saveStatus = "\(action)失败：\(reason)"
        saveFailure = saveStatus
        canSaveDraftCopy = selectedId.flatMap { contentCache[$0] }.map { draft != $0 } ?? false
        if !restoring {
            if !didAlertSaveFailure && showsSaveFailureAlert {
                didAlertSaveFailure = true
                let alert = NSAlert()
                alert.messageText = "笔记未能保存"
                alert.informativeText = "\(reason)。\n草稿仍在编辑器里，可以重试保存、另存为新笔记或导出 TXT。"
                alert.runModal()
            }
        }
        return false
    }

    private func sortNotes() {
        // 置顶优先,组内按修改时间倒序
        notes.sort { a, b in
            let pa = pinnedIds.contains(a.id), pb = pinnedIds.contains(b.id)
            if pa != pb { return pa }
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            return a.id < b.id
        }
        refreshDerivedState()
    }

    /// 首次有标题时只重命名 file。noteId、历史目录、置顶和 lastSelected 始终保持不变。
    private func renameIfNeeded(id: String) -> Bool {
        renameManifestFailure = nil
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return true }
        let currentStem = notes[idx].url.deletingPathExtension().lastPathComponent
        guard currentStem.range(of: #"^未命名(?:-[0-9]+)?$"#, options: .regularExpression) != nil else { return true }
        let title = firstNonEmptyLine(contentCache[id] ?? "")
        let base = slug(title)
        guard !title.isEmpty, base != currentStem else { return true }
        guard var manifest = vaultManifest, !manifestWriteBlocked else {
            renameManifestFailure = "Vault 清单不可用"
            return false
        }
        let fm = FileManager.default
        let target = unusedId(basedOn: base)
        let url = folder.appendingPathComponent(target + ".md")
        let previous = manifest
        let oldURL = notes[idx].url
        do {
            try manifest.setFile(id: id, file: url.lastPathComponent)
            try fm.moveItem(at: oldURL, to: url) // 先完成正文文件变更，再原子写清单
            vaultManifest = manifest
            try writeVaultManifest()
        } catch {
            vaultManifest = previous
            if fm.fileExists(atPath: url.path), !fm.fileExists(atPath: oldURL.path) {
                try? fm.moveItem(at: url, to: oldURL)
            }
            // 文件移动冲突与清单写失败都报告为未完成；writeCurrentNote 会保留草稿。
            renameManifestFailure = error.localizedDescription
            return false
        }
        notes[idx].url = url
        return true
    }

    // MARK: 快照 / 历史

    private func historyFiles(id: String) -> [URL] {
        let dir = historyFolder.appendingPathComponent(id, isDirectory: true)
        guard isDirectory(historyFolder), isDirectory(dir) else { return [] }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        return ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys))) ?? [])
            .filter { url in
                guard url.pathExtension == "md", let values = try? url.resourceValues(forKeys: keys) else { return false }
                return values.isRegularFile == true && values.isSymbolicLink != true
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func isDirectory(_ url: URL) -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return attributes?[.type] as? FileAttributeType == .typeDirectory
    }

    private func maybeSnapshot(id: String, old: String, new: String, force: Bool = false) throws {
        guard force || !old.isEmpty else { return }
        let fm = FileManager.default
        guard isDirectory(historyFolder) else { throw CocoaError(.fileWriteInvalidFileName) }
        let dir = historyFolder.appendingPathComponent(id, isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        }
        guard isDirectory(dir) else { throw CocoaError(.fileWriteInvalidFileName) }
        let existing = historyFiles(id: id)
        let now = Date()
        // 小改动 5 分钟一份;大改动实时一份;force(如恢复版本前)无条件存档
        if !force,
           let lastURL = existing.last,
           let lastDate = (try? lastURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
           now.timeIntervalSince(lastDate) < Self.snapshotInterval,
           !isLargeChange(from: old, to: new) {
            return
        }
        var stamp = now
        var url = dir.appendingPathComponent(Self.filenameStamp(stamp) + ".md")
        while fm.fileExists(atPath: url.path) {
            stamp = stamp.addingTimeInterval(0.001)
            url = dir.appendingPathComponent(Self.filenameStamp(stamp) + ".md")
        }
        try Data(old.utf8).write(to: url, options: .withoutOverwriting)
        for oldest in existing.prefix(max(0, existing.count + 1 - Self.maxVersions)) {
            try? fm.removeItem(at: oldest)
        }
    }

    private func isLargeChange(from old: String, to new: String) -> Bool {
        var prefix = 0
        for (a, b) in zip(old, new) {
            if a != b { break }
            prefix += 1
        }
        let oldTail = old.dropFirst(prefix)
        let newTail = new.dropFirst(prefix)
        var suffix = 0
        for (a, b) in zip(oldTail.reversed(), newTail.reversed()) {
            if a != b { break }
            suffix += 1
        }
        return max(oldTail.count, newTail.count) - suffix >= Self.snapshotBigChange
    }

    func historyEntries(id: String) -> [HistoryEntry] {
        historyFiles(id: id).reversed().compactMap { url in
            guard let c = try? readNoteFile(url) else { return nil }
            // 文件名时间戳(UTC)才是权威:mtime 在备份/Git 恢复后会变
            let stem = url.deletingPathExtension().lastPathComponent
            let d = Self.dateFromStamp(stem)
                ?? (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                ?? Date()
            return HistoryEntry(id: stem, date: d, content: c)
        }
    }

    /// 恢复历史版本:无论启发式如何,当前内容都会先强制存为一版(对话承诺)
    @discardableResult
    func restore(_ entry: HistoryEntry, noteId: String) -> Bool {
        guard selectedId == noteId, isCurrentNoteEditable else { return false }
        saveTask?.cancel()
        saveTask = nil
        if draft == entry.content && contentCache[noteId] == entry.content { return true }
        return writeCurrentNote(entry.content, restoring: true)
    }

    static func filenameStamp(_ d: Date) -> String { stampFormatterStore.string(from: d) }
    static func dateFromStamp(_ name: String) -> Date? { stampFormatterStore.date(from: name) }

    // MARK: 删除 / 欢迎笔记

    /// 移到废纸篓(可在 Finder 找回);废纸篓失败时不删任何东西,历史跟随正文一起进废纸篓
    func deleteSelected() {
        guard let target = selectedId else { return }
        delete(id: target)
    }

    /// 删除指定的那一条。target 用确认对话框上写的那条笔记的 id:目标要在保存之前定下来,
    /// 见 flushPendingSave(syncExternal:)
    func delete(id target: String) {
        guard flushPendingSave(syncExternal: false) else { return }
        guard notes.contains(where: { $0.id == target }) else { return }
        let id = target
        guard vaultManifest != nil, !manifestWriteBlocked else {
            saveStatus = "删除失败：Vault 清单不可用"
            return
        }
        guard let idx = notes.firstIndex(where: { $0.id == id }) else { return }
        let url = notes[idx].url
        // 文件在磁盘上已经没了(被别的工具删掉,应用还没同步):只把列表刷新一下
        guard FileManager.default.fileExists(atPath: url.path) else { syncExternalEdits(); return }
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
        let history = historyFolder.appendingPathComponent(id, isDirectory: true)
        var historyTrashed = true
        if isDirectory(historyFolder), FileManager.default.fileExists(atPath: history.path) {
            do { try trash(history) } catch { historyTrashed = false }
        }
        var metadataFailures: [String] = []
        if var manifest = vaultManifest {
            let previous = manifest
            manifest.remove(id: id)
            vaultManifest = manifest
            if previous.formatVersion == 1 {
                do { try writeVaultManifest() } catch {
                    vaultManifest = previous
                    metadataFailures.append("正文已移到废纸篓，但清单更新失败：\(error.localizedDescription)")
                }
            }
        }
        contentCache.removeValue(forKey: id)
        fileMetaCache.removeValue(forKey: id)
        notes.remove(at: idx)
        if pinnedIds.remove(id) != nil, !savePins() {
            pinnedIds.insert(id) // 与仍在磁盘上的旧 pins 保持一致；不存在的 ID 会在读取时忽略
            metadataFailures.append("置顶更新失败")
        }
        refreshDerivedState()
        // 删的不是当前笔记时(右键菜单删别的条目)保持选中不变
        if selectedId == id { openNote(notes.first?.id) }
        validateTagFilter()
        if !metadataFailures.isEmpty {
            saveStatus = metadataFailures.joined(separator: "；")
        } else if !historyTrashed {
            saveStatus = "正文已移到废纸篓 · 历史快照仍保留在原目录"
        }
    }

    private func seedWelcomeIfNeeded() {
        // 用目录内 .seeded 标记而不是「没有 .md」判断:
        // 用户删光笔记后,下次启动不应再生成欢迎笔记
        let marker = folder.appendingPathComponent(".seeded")
        // 目录读不了时不知道里面有没有笔记:不写欢迎笔记,也不写标记
        guard let mdFiles = try? listNoteFiles(in: folder) else { return }
        guard vaultManifest != nil, !manifestWriteBlocked else { return }
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        if !mdFiles.isEmpty {
            try? Data().write(to: marker, options: .withoutOverwriting)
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
        do {
            try createFile(content: welcome, base: "欢迎使用闪记")
            try Data().write(to: marker, options: .withoutOverwriting)
        } catch {
            // 若目录暂时不可写，下次启动会再试。
        }
        loadAll()
    }
}


// MARK: - 同步扩展点（给 SyncEngine 用）
//
// 原则：同步引擎不直接改 NoteStore 的任何缓存。远端来的内容一律先原子写到磁盘，再走 syncExternalEdits()
// 这条已被大量测试覆盖的路径让 NoteStore 自己吸收——和「别的编辑器改了文件」完全一样。
// 这里只开放同步需要的最少几个入口。

extension NoteStore {
    /// 同步用的目录 / 清单 / 置顶访问
    var syncFolder: URL { folder }
    var syncPinnedIds: Set<String> { pinnedIds }

    /// 列出当前库里的全部笔记：noteId → 文件 URL。清单坏了返回 nil（同步不能在清单不可用时写任何东西）
    func syncNoteURLs() -> [String: URL]? {
        guard let files = try? listNoteFiles(in: folder), var manifest = try? readManifest(in: folder) else { return nil }
        return try? manifest.locate(files: files)
    }

    /// 当前笔记是否有未保存的改动。有同步就不能碰它的磁盘文件
    var syncCurrentHasUnsavedDraft: Bool {
        guard let id = selectedId, let cached = contentCache[id] else { return false }
        return draft != cached
    }

    /// 把远端正文落到磁盘并让 NoteStore 吸收。不打断当前选中的笔记。
    /// - noteId 已存在：覆盖原文件（当前笔记有未保存草稿时拒绝——调用方要先走冲突副本）
    /// - noteId 不存在：按 fileName 新建并登记清单
    /// 返回实际写入的文件名
    @discardableResult
    func syncWrite(content: String, noteId: String, fileName: String, createdAt: Int64?) throws -> String {
        guard vaultManifest != nil, !manifestWriteBlocked else {
            throw VaultFormatError.invalid("Vault 清单不可用，同步拒绝写入")
        }
        if let existing = syncNoteURLs()?[noteId] {
            if noteId == selectedId && syncCurrentHasUnsavedDraft {
                throw VaultFormatError.invalid("正在编辑的笔记不能被同步覆盖")
            }
            // 远端内容覆盖本地之前留一份历史：否则本地上一版只剩冲突副本那一条路可找回
            if let old = try? readNoteFile(existing), old != content {
                try? maybeSnapshot(id: noteId, old: old, new: content, force: true)
            }
            try writeNoteFile(content, to: existing)
            syncRefreshAfterExternalChange()
            return existing.lastPathComponent
        }
        // 新建：不切换选中笔记的 createFile
        let base = syncUnusedFileBase(fileName)
        let ext = "md"
        let file = base + "." + ext
        var manifest = vaultManifest!
        let id = noteId
        guard manifest.records[id] == nil else { throw VaultFormatError.invalid("noteId 已被占用") }
        let url = folder.appendingPathComponent(file)
        try Data(content.utf8).write(to: url, options: .withoutOverwriting)
        let previous = manifest
        do {
            try manifest.register(id: id, file: file, createdAt: createdAt ?? Int64(Date().timeIntervalSince1970 * 1000))
            vaultManifest = manifest
            try writeVaultManifest()
        } catch {
            vaultManifest = previous
            throw error
        }
        syncRefreshAfterExternalChange()
        return file
    }

    /// 远端删除：移进废纸篓（保持「可找回」）。正在编辑且有草稿的笔记由调用方先另存
    func syncTrash(noteId: String) throws {
        let trash: (URL) throws -> Void = trashHandler ?? { u in try FileManager.default.trashItem(at: u, resultingItemURL: nil) }
        if let url = syncNoteURLs()?[noteId] {
            if noteId == selectedId && syncCurrentHasUnsavedDraft {
                throw VaultFormatError.invalid("正在编辑的笔记不能被同步删除")
            }
            try trash(url)
            // 和手动删除一样：历史目录跟进废纸篓，保持「可找回」
            let history = historyFolder.appendingPathComponent(noteId, isDirectory: true)
            if isDirectory(historyFolder), FileManager.default.fileExists(atPath: history.path) {
                try? trash(history)
            }
        }
        // 清单里注销（文件已经不在了也要做）。不清的话这个 noteId 以后被另一端恢复时，
        // syncWrite 走新建分支会撞上「noteId 已被占用」，永远恢复不了
        if var manifest = vaultManifest, manifest.records[noteId] != nil {
            let previous = manifest
            manifest.remove(id: noteId)
            vaultManifest = manifest
            if previous.formatVersion == 1 {
                do { try writeVaultManifest() }
                catch { vaultManifest = previous; throw error }
            }
        }
        syncRefreshAfterExternalChange()
    }

    /// 写置顶（远端赢了）。只改内存集合 + 原子写 .pins.json，不触发清单迁移
    func syncApplyPins(_ pins: [String: Bool]) throws {
        let before = pinnedIds
        for (id, on) in pins {
            guard VaultManifest.validId(id) else { continue }
            if on { pinnedIds.insert(id) } else { pinnedIds.remove(id) }
        }
        if !savePins() {
            pinnedIds = before
            throw VaultFormatError.invalid("置顶写入失败：\(saveStatus)")
        }
        sortNotes()
    }

    /// 让 NoteStore 按既有路径吸收磁盘上的外部改动
    func syncRefreshAfterExternalChange() {
        syncExternalEdits()
    }

    /// 选一个没被占用的文件名 stem（和 unusedId 同样的规则，但同步进来的文件名可能带 -N 后缀）
    private func syncUnusedFileBase(_ wanted: String) -> String {
        let fm = FileManager.default
        var stem = wanted.isEmpty ? "未命名" : wanted
        var suffix = 2
        // 库目录里可能有另一端（鸿蒙）经同步盘放过来的 .txt；同名 .md/.txt 算占用，避免新文件把它盖掉或混淆
        func reserved(_ candidate: String) -> Bool {
            ["md", "txt"].contains { ext in
                let file = candidate + "." + ext
                return fm.fileExists(atPath: folder.appendingPathComponent(file).path)
                    || vaultManifest?.records.contains(where: { $0.value["file"] as? String == file }) == true
            }
        }
        while reserved(stem) {
            stem = "\(wanted)-\(suffix)"
            suffix += 1
        }
        return stem
    }
}
