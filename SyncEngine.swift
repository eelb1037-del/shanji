// 闪记跨端同步（macOS 端）：与 sync-server/ 的协议对接。
//
// 设计约束：
// - 离线优先。断网、鉴权失败、服务端 5xx 都不影响本地写作和自动保存；同步失败只记状态，不弹模态框
// - 不碰 NoteStore 的私有缓存。同步引擎只做三件事：读磁盘算 sha256 找出本地改动（Scan）、
//   把远端改动以「外部编辑」的身份原子写到文件再让 NoteStore 按既有路径吸收（Pull）、把本地改动推上去（Push）
// - 绝不静默丢数据。同一篇两端都改过：本地版本另存为「（冲突副本）」，原 noteId 接受远端版本
// - 鉴权 Token 只存 Keychain，绝不写进笔记目录；同步状态存在 <vault>/.shanji-sync.json，备份 ZIP 不包含它
//
// 这个文件只依赖 Foundation / CryptoKit，不碰 UI；I/O 通过 SyncVaultIO 注入，便于用临时目录测试。

import Foundation
import CryptoKit

// MARK: - 协议模型

enum SyncProtocol {
    static let version = 1
    static let maxContentBytes = 512 * 1024
    static let maxBatch = 500
}

struct SyncRemoteNote: Decodable, Equatable {
    let noteId: String
    let rev: Int
    let seq: Int
    let content: String
    let createdAt: Int64?
    let updatedAt: Int64
    let deleted: Bool
    let deletedAt: Int64?
}

struct SyncRemotePin: Decodable, Equatable {
    let noteId: String
    let pinned: Bool
    let updatedAt: Int64
    let seq: Int
}

struct SyncChangesResponse: Decodable {
    let ok: Bool
    let cursor: Int
    let hasMore: Bool
    let notes: [SyncRemoteNote]
    let pins: [SyncRemotePin]
}

struct SyncPushNote: Encodable, Equatable {
    let noteId: String
    let baseRev: Int
    let content: String
    let createdAt: Int64?
    let updatedAt: Int64
    let deleted: Bool
}

struct SyncPushPin: Encodable, Equatable {
    let noteId: String
    let pinned: Bool
    let updatedAt: Int64
}

struct SyncPushRequest: Encodable {
    let deviceId: String
    let notes: [SyncPushNote]
    let pins: [SyncPushPin]
}

struct SyncPushResultNote: Decodable {
    let status: String          // applied | conflict | error
    let noteId: String
    let rev: Int?
    let seq: Int?
    let serverNote: SyncRemoteNote?
    let message: String?
}

struct SyncPushResultPin: Decodable {
    let status: String
    let noteId: String
    let pinned: Bool?
    let updatedAt: Int64?
    let seq: Int?
    let message: String?
}

struct SyncPushResponse: Decodable {
    let ok: Bool
    let notes: [SyncPushResultNote]
    let pins: [SyncPushResultPin]
}

struct SyncErrorResponse: Decodable {
    let ok: Bool
    let error: String
}

// MARK: - 本地同步状态（<vault>/.shanji-sync.json）

/// 每个 noteId 在本地的同步状态
struct SyncNoteState: Codable, Equatable {
    var rev: Int                 // 服务端给的版本号；0 = 服务端还没有这条
    var sha256: String           // 上次确认与服务端一致的正文（LF 归一化后）的哈希
    var deleted: Bool            // 服务端视角里这条是否已删除（墓碑）
    var updatedAt: Int64
}

struct SyncPinState: Codable, Equatable {
    var pinned: Bool
    var updatedAt: Int64
}

struct SyncStateFile: Codable, Equatable {
    var schemaVersion: Int
    var deviceId: String
    var cursor: Int
    var notes: [String: SyncNoteState]
    var pins: [String: SyncPinState]

    static func initial(deviceId: String) -> SyncStateFile {
        SyncStateFile(schemaVersion: SyncProtocol.version, deviceId: deviceId, cursor: 0, notes: [:], pins: [:])
    }
}

// MARK: - 错误

enum SyncError: Error, LocalizedError {
    case notConfigured
    case badUrl
    case http(Int, String)
    case network(String)
    case unauthorized
    case tooLarge(String)
    case corruptState(String)
    case io(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "没有配置同步服务器"
        case .badUrl: return "服务器地址格式不对"
        case .http(let code, let message): return "服务器返回 HTTP \(code)\(message.isEmpty ? "" : "：\(message)")"
        case .network(let message): return "连接不上服务器：\(message)"
        case .unauthorized: return "鉴权失败：请检查 Token"
        case .tooLarge(let id): return "笔记 \(id) 超过 512 KiB，无法同步"
        case .corruptState(let message): return "同步状态文件读不出来：\(message)"
        case .io(let message): return message
        }
    }
}

// MARK: - 哈希

enum SyncHash {
    /// 正文先归一成 LF 再算 SHA-256，和服务端、鸿蒙端一致
    static func sha256(_ text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - I/O 抽象

/// 同步引擎看到的笔记库。生产实现包着 NoteStore；测试用临时目录实现。
/// 所有正文都按 LF 归一化返回（和 NoteStore.readNoteFile 一致）。
protocol SyncVaultIO: AnyObject {
    /// 当前库里的全部笔记：noteId → 文件名（不含目录）
    func noteFiles() throws -> [String: String]
    /// 读正文；文件不存在或不合法返回 nil
    func readNote(noteId: String) throws -> String?
    /// 把远端内容写成一篇笔记。file 已存在就覆盖；不存在就新建并登记到清单。
    /// 实现必须：原子写、更新清单、让 NoteStore 的缓存跟上（不能被当成需要覆盖草稿的外部修改）
    func writeRemoteContent(_ content: String, noteId: String, preferFile file: String?) throws -> String
    /// 把一篇笔记移到废纸篓（远端删除）。实现在当前笔记被删除时要切到下一篇
    func trashRemote(noteId: String) throws
    /// 当前置顶集合，以及置顶发生的时间（毫秒）
    func pinnedIds() -> [String: Int64]
    /// 写置顶（远端来的）。实现要同时更新内存里的 pinnedIds 和 .pins.json
    func applyRemotePins(_ pins: [String: Bool]) throws
    /// 这条笔记现在是否「正在被编辑且有未保存的改动」。是的话同步不能动它，要走冲突副本
    func hasUnsavedDraft(noteId: String) -> Bool
    /// 废纸篓路径（给冲突副本用：本地版本要先落成一篇新笔记）
    func folderURL() -> URL
}

// MARK: - 客户端

/// HTTPS 客户端。只做三个接口，Bearer 鉴权。
final class SyncClient {
    let baseURL: URL
    let token: String
    private let session: URLSession
    /// 测试注入：拦截请求返回固定响应
    var interceptor: ((URLRequest) -> (Int, Data))?

    init(baseURL: URL, token: String, session: URLSession? = nil) {
        self.baseURL = baseURL
        self.token = token
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 60
            config.httpAdditionalHeaders = ["Accept": "application/json"]
            self.session = URLSession(configuration: config)
        }
    }

    func request(_ method: String, path: String, body: Data? = nil) async throws -> Data {
        guard var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false) else {
            throw SyncError.badUrl
        }
        // path 里带了 ?since= 这样的查询串时 URLComponents 会把它当成路径的一部分，手动拆开
        if let q = path.firstIndex(of: "?") {
            components.path = baseURL.path + path[path.startIndex..<q]
            components.percentEncodedQuery = String(path[path.index(after: q)...])
        }
        guard let url = components.url else { throw SyncError.badUrl }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        if let interceptor {
            let (status, data) = interceptor(req)
            return try Self.check(status, data)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw SyncError.network(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw SyncError.network("不是 HTTP 响应") }
        return try Self.check(http.statusCode, data)
    }

    private static func check(_ status: Int, _ data: Data) throws -> Data {
        if status == 401 { throw SyncError.unauthorized }
        guard (200..<300).contains(status) else {
            let message = (try? JSONDecoder().decode(SyncErrorResponse.self, from: data))?.error ?? ""
            if status >= 500 { throw SyncError.network("服务器错误 HTTP \(status)") }
            throw SyncError.http(status, message)
        }
        return data
    }

    func health() async throws -> (cursor: Int, noteCount: Int) {
        let data = try await request("GET", path: "/api/v1/health")
        let r = try JSONDecoder().decode(SyncHealthResponse.self, from: data)
        return (r.cursor, r.noteCount)
    }

    /// 追平 since 之后的所有变更，循环到 hasMore 为 false
    func changes(since: Int) async throws -> (cursor: Int, notes: [SyncRemoteNote], pins: [SyncRemotePin]) {
        var cursor = since
        var notes: [SyncRemoteNote] = []
        var pins: [SyncRemotePin] = []
        for _ in 0..<1000 {
            let data = try await request("GET", path: "/api/v1/changes?since=\(cursor)")
            let page = try JSONDecoder().decode(SyncChangesResponse.self, from: data)
            notes.append(contentsOf: page.notes)
            pins.append(contentsOf: page.pins)
            cursor = page.cursor
            if !page.hasMore { break }
        }
        return (cursor, notes, pins)
    }

    func push(_ push: SyncPushRequest) async throws -> SyncPushResponse {
        let body = try JSONEncoder().encode(push)
        let data = try await request("POST", path: "/api/v1/push", body: body)
        return try JSONDecoder().decode(SyncPushResponse.self, from: data)
    }
}

private struct SyncHealthResponse: Decodable {
    let ok: Bool
    let cursor: Int
    let noteCount: Int
}

// MARK: - 同步计划（纯逻辑，不碰 I/O）

/// 一次 Scan 得到的本地快照
struct SyncLocalSnapshot {
    var files: [String: String]              // noteId → 文件名
    var hashes: [String: String]             // noteId → 正文（LF 归一）的 sha256；读不出来的不在里面
    var pins: [String: Int64]                // noteId → 置顶时间；只在置顶集合里的才有
    /// 正在编辑且有未保存改动的。这些笔记同步不能动它的磁盘文件：NoteStore 保存前会核对磁盘没被改过，
    /// 改了会让下一次自动保存报「已被外部修改」
    var unsavedDraftIds: Set<String> = []
}

/// 对一篇笔记本轮要做什么
enum SyncNoteAction: Equatable {
    /// 把远端正文写到本地
    case writeRemote(content: String, preferFile: String?, createdAt: Int64?)
    /// 本地移进废纸篓（远端删了）
    case trashLocal
    /// 本地改动推上去（content 由执行层从磁盘读）
    case pushLocal
    /// 本地删除推上去
    case pushDelete
    /// 两边都改了：本地版本另存为新笔记（执行层读盘后登记到 plan.conflicts），本体接远端正文
    case conflictThenWriteRemote(content: String, preferFile: String?, createdAt: Int64?)
    /// 两边都改了：本地版本另存为新笔记，本体接受远端删除
    case conflictThenTrash
    /// 什么都不做，只把状态对齐
    case none
}

/// 一轮同步要做的全部事。执行顺序：conflict 的另存 → writeRemote → trashLocal → pins → push
struct SyncPlan {
    /// 每篇的动作。key 是 noteId
    var actions: [String: SyncNoteAction] = [:]
    /// 冲突另存的新笔记：noteId → 内容。它们是本地新建的，之后会走 pushLocal
    var conflicts: [String: String] = [:]
    /// 要写的置顶（远端赢了）
    var applyPins: [String: Bool] = [:]
    /// 要推的置顶（本地赢了 / 远端没这条）
    var pushPins: [SyncPushPin] = []
    /// 本轮之后每个 noteId 的状态（只包含本轮碰过的）
    var states: [String: SyncNoteState] = [:]
    var pinStates: [String: SyncPinState] = [:]
    var cursor: Int = 0
    var summary: String = ""

    var pushIds: [String] { actions.compactMap { $0.value == .pushLocal || $0.value == .pushDelete ? $0.key : nil } }
    var writeIds: [String] {
        actions.compactMap {
            switch $0.value {
            case .writeRemote, .conflictThenWriteRemote: return $0.key
            default: return nil
            }
        }
    }
    var trashIds: [String] {
        actions.compactMap {
            switch $0.value {
            case .trashLocal, .conflictThenTrash: return $0.key
            default: return nil
            }
        }
    }
    /// 冲突的 noteId（本地版本要另存）
    var conflictIds: [String] {
        actions.compactMap {
            switch $0.value {
            case .conflictThenWriteRemote, .conflictThenTrash: return $0.key
            default: return nil
            }
        }
    }
}

enum SyncPlanner {
    static let conflictSuffix = "（冲突副本）"

    /// 正文 → 安全的文件名（不含扩展名）：首行标题，去掉文件系统不允许的字符和末尾的 #标签
    static func fileName(for content: String, fallback: String) -> String {
        let firstLine = content.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        var stem = firstLine.trimmingCharacters(in: .whitespaces)
        if stem.isEmpty { stem = fallback }
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|#\n\r\t")
        stem = stem.components(separatedBy: bad).joined(separator: "-")
        stem = stem.replacingOccurrences(of: #"(?:\s+#[\p{L}\p{N}_-]{1,32})+\s*$"#, with: "", options: .regularExpression)
        stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        if stem.isEmpty || stem == "." || stem == ".." { stem = fallback }
        return String(stem.prefix(80))
    }

    /// 冲突副本的首行标题
    static func conflictContent(from local: String) -> String {
        var lines = local.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = lines.first else { return conflictSuffix + "\n" }
        lines[0] = first + conflictSuffix
        return lines.joined(separator: "\n")
    }

    /// - Parameters:
    ///   - remote: 本轮拉到的远端变更（多页已合并；同一 noteId 只有一条，变更流是「最新状态」）
    ///   - state: 旧的同步状态
    ///   - now: 当前毫秒时间，给本地的删除/置顶打 updatedAt
    static func compute(snapshot: SyncLocalSnapshot,
                        remoteNotes: [SyncRemoteNote],
                        remotePins: [SyncRemotePin],
                        state oldState: SyncStateFile,
                        cursor newCursor: Int,
                        now: Int64) -> SyncPlan {
        var plan = SyncPlan()
        plan.cursor = newCursor
        var states = oldState.notes
        var pinStates = oldState.pins
        var remoteById: [String: SyncRemoteNote] = [:]
        for n in remoteNotes { remoteById[n.noteId] = n }
        var allIds = Set(snapshot.hashes.keys).union(states.keys).union(remoteById.keys)
        allIds.formUnion(oldState.pins.keys)

        for noteId in allIds.sorted() {
            let st = states[noteId] ?? SyncNoteState(rev: 0, sha256: "", deleted: false, updatedAt: 0)
            let localHash = snapshot.hashes[noteId]
            let exists = localHash != nil
            // 本地相对「上次确认」有没有变：新笔记、内容变了、或服务端删过但本地又有内容
            let localChanged: Bool = {
                guard exists else { return false }
                return st.rev == 0 || st.sha256 != localHash || st.deleted
            }()
            let localDeleted = !exists && st.rev > 0 && !st.deleted
            let rn = remoteById[noteId]
            let remoteHash = rn.map { SyncHash.sha256($0.content) }

            let action: SyncNoteAction
            var newState = st
            switch (exists, localChanged, localDeleted, rn?.deleted) {
            // ---- 远端没提这篇 ----
            case (false, _, false, nil):
                // 本地没有、远端没有、也不是本地删的：什么都不做（可能是只在 pins 里出现过的 id）
                action = .none
            case (false, _, true, nil):
                // 本地删了：推删除
                action = .pushDelete
                newState = SyncNoteState(rev: st.rev, sha256: "", deleted: true, updatedAt: now)
            case (true, false, _, nil):
                // 本地没变：什么都不做
                action = .none
            case (true, true, _, nil):
                // 本地新笔记或改过：推上去
                action = .pushLocal
            // ---- 远端是正文 ----
            case (false, _, _, false):
                // 本地没有：拉下来
                action = .writeRemote(content: rn!.content, preferFile: nil, createdAt: rn!.createdAt)
                newState = SyncNoteState(rev: rn!.rev, sha256: remoteHash!, deleted: false, updatedAt: rn!.updatedAt)
            case (true, false, _, false):
                if localHash == remoteHash && st.rev == rn!.rev {
                    // 两边一样且 rev 一致（重试幂等）：不动
                    action = .none
                } else {
                    // 本地没改：接受远端（含 rev 快进）
                    action = .writeRemote(content: rn!.content, preferFile: snapshot.files[noteId], createdAt: rn!.createdAt)
                    newState = SyncNoteState(rev: rn!.rev, sha256: remoteHash!, deleted: false, updatedAt: rn!.updatedAt)
                }
            case (true, true, _, false):
                if localHash == remoteHash {
                    // 内容其实一样（比如另一台推了同样的内容）：只快进 rev，不推
                    action = .none
                    newState = SyncNoteState(rev: rn!.rev, sha256: remoteHash!, deleted: false, updatedAt: rn!.updatedAt)
                } else {
                    // 两边都改了且不同：本地版本另存，本体接远端
                    action = .conflictThenWriteRemote(content: rn!.content, preferFile: snapshot.files[noteId], createdAt: rn!.createdAt)
                    newState = SyncNoteState(rev: rn!.rev, sha256: remoteHash!, deleted: false, updatedAt: rn!.updatedAt)
                }
            // ---- 远端删除 ----
            case (false, _, _, true):
                // 本地也没有（或本地也删了）：记墓碑
                action = .none
                newState = SyncNoteState(rev: rn!.rev, sha256: "", deleted: true, updatedAt: rn!.updatedAt)
            case (true, false, _, true):
                // 本地没改：接受删除
                action = .trashLocal
                newState = SyncNoteState(rev: rn!.rev, sha256: "", deleted: true, updatedAt: rn!.updatedAt)
            case (true, true, _, true):
                // 远端删了、本地改了：本地版本另存，本体删
                action = .conflictThenTrash
                newState = SyncNoteState(rev: rn!.rev, sha256: "", deleted: true, updatedAt: rn!.updatedAt)
            }
            if action != .none { plan.actions[noteId] = action }
            if newState != st { states[noteId] = newState }

            // 冲突副本是一个新 noteId，本轮就推上去（rev 0），另一端也能看到。内容由执行层从磁盘读
            if case .conflictThenWriteRemote = action { plan.conflicts[noteId] = "" }
            if case .conflictThenTrash = action { plan.conflicts[noteId] = "" }
        }

        // 置顶：按 noteId 各自 LWW。本地有改动时间且 >= 远端就推，否则接受远端
        var remotePinById: [String: SyncRemotePin] = [:]
        for p in remotePins { remotePinById[p.noteId] = p }
        let pinIds = Set(snapshot.pins.keys).union(pinStates.keys).union(remotePinById.keys)
        for noteId in pinIds.sorted() {
            let pst = pinStates[noteId] ?? SyncPinState(pinned: false, updatedAt: 0)
            let localTime = snapshot.pins[noteId]
            let localPinned = localTime != nil
            let rp = remotePinById[noteId]
            // 本地相对上次确认有没有变：置顶状态不同，或时间不同（togglePin 每次都会给新时间）
            let localPinChanged = localPinned != pst.pinned || (localTime != nil && localTime != pst.updatedAt)
            // 本地取消了置顶时磁盘上已经没有这条记录，拿不到「何时取消」；用 now 参与比较。
            // 不能用 0：那样永远比不过远端，本地的取消就会被远端盖回去
            let localEffectiveTime = localTime ?? now
            if let rp {
                if localPinChanged && localEffectiveTime >= rp.updatedAt {
                    plan.pushPins.append(SyncPushPin(noteId: noteId, pinned: localPinned, updatedAt: localEffectiveTime))
                    pinStates[noteId] = SyncPinState(pinned: localPinned, updatedAt: localEffectiveTime)
                } else {
                    if localPinned != rp.pinned { plan.applyPins[noteId] = rp.pinned }
                    pinStates[noteId] = SyncPinState(pinned: rp.pinned, updatedAt: rp.updatedAt)
                }
            } else if localPinChanged {
                plan.pushPins.append(SyncPushPin(noteId: noteId, pinned: localPinned, updatedAt: localEffectiveTime))
                pinStates[noteId] = SyncPinState(pinned: localPinned, updatedAt: localEffectiveTime)
            }
        }

        plan.states = states
        plan.pinStates = pinStates
        var parts: [String] = []
        if !plan.writeIds.isEmpty { parts.append("拉取 \(plan.writeIds.count) 篇") }
        if !plan.trashIds.isEmpty { parts.append("删除 \(plan.trashIds.count) 篇") }
        if !plan.conflicts.isEmpty { parts.append("\(plan.conflicts.count) 篇冲突已另存") }
        let pushing = plan.pushIds.count + plan.conflicts.count + plan.pushPins.count
        if pushing > 0 { parts.append("推送 \(pushing) 项") }
        plan.summary = parts.isEmpty ? "已是最新" : parts.joined(separator: "，")
        return plan
    }
}
