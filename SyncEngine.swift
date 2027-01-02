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

struct SyncRemoteNote: Codable, Equatable {
    let noteId: String
    let rev: Int
    let seq: Int
    let content: String
    let createdAt: Int64?
    let updatedAt: Int64
    let deleted: Bool
    let deletedAt: Int64?
}

struct SyncRemotePin: Codable, Equatable {
    let noteId: String
    let pinned: Bool
    let updatedAt: Int64
    let seq: Int
}

struct SyncChangesResponse: Codable {
    let ok: Bool
    let cursor: Int
    let hasMore: Bool
    let notes: [SyncRemoteNote]
    let pins: [SyncRemotePin]
    /// 服务端此刻的最大 seq。比本地游标还小 = 服务端从备份恢复过，要从头拉（老服务端不带回这个字段）
    var upper: Int? = nil
}

struct SyncPushNote: Codable, Equatable {
    let noteId: String
    let baseRev: Int
    let content: String
    let createdAt: Int64?
    let updatedAt: Int64
    let deleted: Bool
}

struct SyncPushPin: Codable, Equatable {
    let noteId: String
    let pinned: Bool
    let updatedAt: Int64
}

struct SyncPushRequest: Codable {
    let deviceId: String
    let notes: [SyncPushNote]
    let pins: [SyncPushPin]
}

struct SyncPushResultNote: Codable {
    let status: String          // applied | conflict | error
    let noteId: String
    let rev: Int?
    let seq: Int?
    let serverNote: SyncRemoteNote?
    let message: String?
}

struct SyncPushResultPin: Codable {
    let status: String
    let noteId: String
    let pinned: Bool?
    let updatedAt: Int64?
    let seq: Int?
    let message: String?
}

struct SyncPushResponse: Codable {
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
    /// 本机见过的服务端最大 seq。服务端的 upper 比它还小 = 服务端从备份恢复过。
    /// 不能拿 cursor 代替：推送不会前移 cursor，只推不拉的设备 cursor 可能一直是 0
    var maxSeqSeen: Int
    var notes: [String: SyncNoteState]
    var pins: [String: SyncPinState]

    static func initial(deviceId: String) -> SyncStateFile {
        SyncStateFile(schemaVersion: SyncProtocol.version, deviceId: deviceId, cursor: 0, maxSeqSeen: 0, notes: [:], pins: [:])
    }

    // 老状态文件没有 maxSeqSeen：解码时补 0
    init(schemaVersion: Int, deviceId: String, cursor: Int, maxSeqSeen: Int, notes: [String: SyncNoteState], pins: [String: SyncPinState]) {
        self.schemaVersion = schemaVersion; self.deviceId = deviceId; self.cursor = cursor
        self.maxSeqSeen = maxSeqSeen; self.notes = notes; self.pins = pins
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        deviceId = try c.decode(String.self, forKey: .deviceId)
        cursor = try c.decodeIfPresent(Int.self, forKey: .cursor) ?? 0
        maxSeqSeen = try c.decodeIfPresent(Int.self, forKey: .maxSeqSeen) ?? cursor
        notes = try c.decodeIfPresent([String: SyncNoteState].self, forKey: .notes) ?? [:]
        pins = try c.decodeIfPresent([String: SyncPinState].self, forKey: .pins) ?? [:]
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
        // 去掉末尾的斜杠：用户填 https://host:8446/ 时，health 走 appendingPathComponent 没事，
        // 带 ?since= 的 changes 却会拼出 //api/v1/changes，被 Caddy 的路径白名单 404
        var text = baseURL.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        self.baseURL = URL(string: text) ?? baseURL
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
        // 手拼 components：appendingPathComponent 会把 ?since= 当成路径的一部分去转义
        var components = URLComponents()
        components.scheme = baseURL.scheme
        components.host = baseURL.host
        components.port = baseURL.port
        let q = path.firstIndex(of: "?")
        components.path = baseURL.path + path[..<(q ?? path.endIndex)]
        if let q { components.percentEncodedQuery = String(path[path.index(after: q)...]) }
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

    /// 设置页「测试连接」：还没保存配置时也要能测
    func testConnection() async -> String {
        do {
            let h = try await health()
            return "连接正常 · 服务器上 \(h.noteCount) 篇"
        } catch let e as SyncError {
            return e.errorDescription ?? "连接失败"
        } catch {
            return error.localizedDescription
        }
    }

    /// 追平 since 之后的所有变更，循环到 hasMore 为 false。
    /// 同时返回服务端此刻的最大 seq（老服务端不回 upper 时为 nil），调用方拿它和本机见过的最大 seq 比，判断服务端有没有回滚
    func changes(since: Int) async throws -> (cursor: Int, notes: [SyncRemoteNote], pins: [SyncRemotePin], upper: Int?) {
        var cursor = since
        var notes: [SyncRemoteNote] = []
        var pins: [SyncRemotePin] = []
        var upper: Int?
        for _ in 0..<1000 {
            let data = try await request("GET", path: "/api/v1/changes?since=\(cursor)")
            let page = try JSONDecoder().decode(SyncChangesResponse.self, from: data)
            upper = page.upper ?? upper
            notes.append(contentsOf: page.notes)
            pins.append(contentsOf: page.pins)
            cursor = page.cursor
            if !page.hasMore { break }
        }
        return (cursor, notes, pins, upper)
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
            // 远端这条不比我上次确认的新（rev ≤ st.rev）：多半是本机上一轮推上去的回声，也可能是更旧的版本。
            // 当作「远端没提」——否则本机连改两次，第二次就会被自己的回声判成冲突
            let rn: SyncRemoteNote? = {
                guard let raw = remoteById[noteId] else { return nil }
                return (st.rev > 0 && raw.rev <= st.rev) ? nil : raw
            }()
            let remoteHash = rn.map { SyncHash.sha256($0.content) }

            let action: SyncNoteAction
            var newState = st
            switch (exists, localChanged, localDeleted, rn?.deleted) {
            // ---- 远端没提这篇 ----
            case (false, _, false, nil):
                // 本地没有、远端没有、也不是本地删的：什么都不做（可能是只在 pins 里出现过的 id）
                action = .none
            case (false, _, true, nil):
                // 本地删了（且远端没有更新的版本）：推删除。不能拉回来——那会把用户刚删的笔记复活。
                // 状态先不改成墓碑：等推送 applied 之后协调器再记，推失败了下一轮才会重试
                action = .pushDelete
            case (true, false, _, nil):
                // 本地没变：什么都不做
                action = .none
            case (true, true, _, nil):
                // 本地新笔记或改过：推上去
                action = .pushLocal
            // ---- 远端是正文 ----
            case (false, _, _, false):
                // 本地没有，或本地删了但远端又改了（rn.rev > st.rev，上面没被滤掉）：拉下来，以远端为准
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
            // 本地相对上次确认有没有变：置顶状态不同，或时间不同
            let localPinChanged = localPinned != pst.pinned || (localTime != nil && localTime != pst.updatedAt)
            // 本地改动的时间一律取 now：.pins.json 不记时间，拿不到「何时点的」。不能用上次确认的时间，
            // 更不能用 0（新置顶会带着 1970 年的时间戳，永远输给任何带真实时间的远端记录）
            let changedAt = now
            // 待推的置顶不改 pinStates：applied 之后协调器再记，推失败了下一轮才会重试
            if let rp {
                if localPinChanged && changedAt >= rp.updatedAt {
                    plan.pushPins.append(SyncPushPin(noteId: noteId, pinned: localPinned, updatedAt: changedAt))
                } else {
                    if localPinned != rp.pinned { plan.applyPins[noteId] = rp.pinned }
                    pinStates[noteId] = SyncPinState(pinned: rp.pinned, updatedAt: rp.updatedAt)
                }
            } else if localPinChanged {
                plan.pushPins.append(SyncPushPin(noteId: noteId, pinned: localPinned, updatedAt: changedAt))
            }
        }

        plan.states = states
        plan.pinStates = pinStates
        plan.summary = summarize(plan)
        return plan
    }

    /// 汇总文案。协调器过滤掉本轮跳过的条目后要重新算
    static func summarize(_ plan: SyncPlan) -> String {
        var parts: [String] = []
        if !plan.writeIds.isEmpty { parts.append("拉取 \(plan.writeIds.count) 篇") }
        if !plan.trashIds.isEmpty { parts.append("删除 \(plan.trashIds.count) 篇") }
        if !plan.conflicts.isEmpty { parts.append("\(plan.conflicts.count) 篇冲突已另存") }
        let pushing = plan.pushIds.count + plan.conflicts.count + plan.pushPins.count
        if pushing > 0 { parts.append("推送 \(pushing) 项") }
        return parts.isEmpty ? "已是最新" : parts.joined(separator: "，")
    }
}

// MARK: - 协调器

/// 一轮同步的结果
struct SyncRunResult {
    var ok: Bool
    var summary: String
    var error: String?
}

/// 把 Scan → Pull → Plan → 执行 → Push 串起来。严格单飞：同一时刻只跑一轮。
/// @MainActor：NoteStore 是主线程隔离的，碰它的地方必须在主线程；网络 await 期间主线程是让出的，UI 不卡
@MainActor
final class SyncCoordinator {
    let store: NoteStore
    let client: SyncClient
    let stateURL: URL
    /// 这份状态属于哪个笔记目录。目录被切换后就不能再照它跑（见 runOnceThrowing 开头）
    let folder: URL
    private(set) var state: SyncStateFile
    var deviceId: String { state.deviceId }
    /// 测试注入：新 noteId 怎么生成
    var makeId: () -> String = { VaultManifest.makeNoteId() }
    /// 测试注入：当前时间（毫秒）
    var now: () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    private var running = false
    /// 最近一轮的结果，给设置页显示
    private(set) var lastResult: SyncRunResult?
    /// 上一轮的计划（测试诊断用）
    private(set) var debugLastPlan: SyncPlan?
    /// 上一轮是否检测到服务端回滚（测试诊断用）
    private(set) var debugRolledBack = false

    /// 读状态文件；不存在就新建（deviceId 用传入的或新生成）
    init(store: NoteStore, client: SyncClient, stateURL: URL, deviceId: String) throws {
        self.store = store
        self.client = client
        self.stateURL = stateURL
        self.folder = store.syncFolder.standardizedFileURL
        if let data = try? Data(contentsOf: stateURL) {
            let decoded = try JSONDecoder().decode(SyncStateFile.self, from: data)
            guard decoded.schemaVersion == SyncProtocol.version else {
                throw SyncError.corruptState("schemaVersion \(decoded.schemaVersion) 不支持")
            }
            self.state = decoded
        } else {
            self.state = SyncStateFile.initial(deviceId: deviceId)
        }
    }

    private func saveState() throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try enc.encode(state)
        data.append(0x0A)
        try data.write(to: stateURL, options: .atomic)
    }

    /// 扫描本地：读每篇正文算哈希，看哪些和上次确认的不一样
    func scan() throws -> SyncLocalSnapshot {
        guard let urls = store.syncNoteURLs() else { throw SyncError.io("Vault 清单不可用，本轮跳过") }
        var files: [String: String] = [:]
        var hashes: [String: String] = [:]
        for (id, url) in urls {
            files[id] = url.lastPathComponent
            if let text = try? store.readNoteFile(url) { hashes[id] = SyncHash.sha256(text) }
        }
        var pins: [String: Int64] = [:]
        for id in store.syncPinnedIds { pins[id] = state.pins[id]?.updatedAt ?? 0 }
        var unsaved: Set<String> = []
        if store.syncCurrentHasUnsavedDraft, let id = store.selectedId { unsaved.insert(id) }
        return SyncLocalSnapshot(files: files, hashes: hashes, pins: pins, unsavedDraftIds: unsaved)
    }

    /// 跑一轮。失败不抛：把错误写进 lastResult，下一轮再试
    @discardableResult
    func runOnce() async -> SyncRunResult {
        if running { return lastResult ?? SyncRunResult(ok: false, summary: "上一轮还没结束", error: nil) }
        running = true
        defer { running = false }
        do {
            let result = try await runOnceThrowing()
            lastResult = result
            return result
        } catch let e as SyncError {
            let r = SyncRunResult(ok: false, summary: "同步失败", error: e.errorDescription)
            lastResult = r
            return r
        } catch {
            let r = SyncRunResult(ok: false, summary: "同步失败", error: error.localizedDescription)
            lastResult = r
            return r
        }
    }

    private func runOnceThrowing() async throws -> SyncRunResult {
        // 目录被切换过：内存里的 state 属于旧目录，照着它跑会把旧目录的笔记全判成「本地删除」、推成墓碑。
        // 这里只拦住；重建协调器由 SyncController 负责
        guard store.syncFolder.standardizedFileURL == folder else {
            throw SyncError.io("笔记目录已切换，等待重新加载同步状态")
        }
        guard let snapshot = try? scan() else { throw SyncError.io("读取本地笔记失败") }
        var pulled = try await client.changes(since: state.cursor)
        // 服务端的最大 seq 比本机见过的还小：它从备份恢复过。从头拉一遍完整状态
        debugRolledBack = false
        if let upper = pulled.upper, upper < state.maxSeqSeen {
            debugRolledBack = true
            pulled = try await client.changes(since: 0)
            // 下调 maxSeqSeen 到回滚后的新基线：不然之后每 30 秒都会继续判定成「又回滚了」并反复全量重拉
            state.maxSeqSeen = pulled.upper ?? upper
            // 重拉结果里没有、本地却记着 rev>0 的笔记，服务端已经没有它们了：把 rev 归零，计划器才会当成新笔记重推。
            // 本地是墓碑的不动（服务端也没有，没什么可删）
            let seen = Set(pulled.notes.map(\.noteId))
            for (id, var st) in state.notes where st.rev > 0 && !seen.contains(id) && !st.deleted {
                st.rev = 0
                state.notes[id] = st
            }
        }
        var plan = SyncPlanner.compute(snapshot: snapshot, remoteNotes: pulled.notes, remotePins: pulled.pins,
                                       state: state, cursor: pulled.cursor, now: now())
        // 正在编辑且有未保存草稿的那篇，本轮跳过：不能动它的磁盘文件，更不能先写冲突副本——
        // 否则这一轮写到一半抛错、状态没存，下一轮会再写一份副本。它的状态保持原样，等草稿保存后再按冲突处理。
        // 游标也要卡在它的远端变更之前：越过去的话，草稿保存后就再也拉不到那条更新，会被当成「远端没提」直接推
        if store.syncCurrentHasUnsavedDraft, let id = store.selectedId {
            let touched = plan.actions[id] != nil || plan.conflicts[id] != nil
            plan.actions[id] = nil
            plan.conflicts[id] = nil
            plan.states[id] = state.notes[id]
            if touched, let rn = pulled.notes.first(where: { $0.noteId == id }) {
                plan.cursor = min(plan.cursor, max(state.cursor, rn.seq - 1))
            }
            plan.summary = SyncPlanner.summarize(plan)
            if touched { plan.summary += "（1 篇正在编辑，稍后处理）" }
        }
        debugLastPlan = plan

        // 1) 冲突：本地版本另存为新笔记（新 noteId，之后推上去）
        var conflictIds: [String: String] = [:]      // 原 noteId → 新 noteId
        for noteId in plan.conflictIds {
            guard let url = store.syncNoteURLs()?[noteId], let local = try? store.readNoteFile(url) else { continue }
            let newId = makeId()
            let copy = SyncPlanner.conflictContent(from: local)
            let base = SyncPlanner.fileName(for: copy, fallback: noteId)
            _ = try store.syncWrite(content: copy, noteId: newId, fileName: base, createdAt: nil)
            conflictIds[noteId] = newId
            state.notes[newId] = SyncNoteState(rev: 0, sha256: SyncHash.sha256(copy), deleted: false, updatedAt: now())
        }

        // 2) 远端正文落盘
        for noteId in plan.writeIds {
            guard let action = plan.actions[noteId] else { continue }
            let content: String, prefer: String?, created: Int64?
            switch action {
            case .writeRemote(let c, let p, let cr), .conflictThenWriteRemote(let c, let p, let cr):
                content = c; prefer = p; created = cr
            default: continue
            }
            let base: String
            if let prefer { base = (prefer as NSString).deletingPathExtension } else { base = SyncPlanner.fileName(for: content, fallback: noteId) }
            try store.syncWrite(content: content, noteId: noteId, fileName: base, createdAt: created)
        }

        // 3) 远端删除
        for noteId in plan.trashIds { try store.syncTrash(noteId: noteId) }

        // 4) 置顶（远端赢了的部分）
        if !plan.applyPins.isEmpty { try store.syncApplyPins(plan.applyPins) }

        // 远端已应用的部分先落盘再推。待推的本地删除 / 置顶此刻还没进状态（计划器不改，见 compute），
        // 所以推送失败的话下一轮仍会把它们当成待推项重试
        state.notes = plan.states
        state.pins = plan.pinStates
        state.cursor = plan.cursor
        if let upper = pulled.upper { state.maxSeqSeen = max(state.maxSeqSeen, upper) }
        try saveState()

        // 5) 推送
        var pushNotes: [SyncPushNote] = []
        for noteId in plan.pushIds {
            guard let action = plan.actions[noteId] else { continue }
            let st = plan.states[noteId] ?? state.notes[noteId]
            switch action {
            case .pushLocal:
                guard let url = store.syncNoteURLs()?[noteId], let text = try? store.readNoteFile(url) else { continue }
                guard text.utf8.count <= SyncProtocol.maxContentBytes else { continue }
                pushNotes.append(SyncPushNote(noteId: noteId, baseRev: st?.rev ?? 0, content: text, createdAt: nil,
                                              updatedAt: now(), deleted: false))
            case .pushDelete:
                pushNotes.append(SyncPushNote(noteId: noteId, baseRev: st?.rev ?? 0, content: "", createdAt: nil,
                                              updatedAt: now(), deleted: true))
            default: continue
            }
        }
        // 冲突副本也推
        for (_, newId) in conflictIds {
            guard let url = store.syncNoteURLs()?[newId], let text = try? store.readNoteFile(url) else { continue }
            pushNotes.append(SyncPushNote(noteId: newId, baseRev: 0, content: text, createdAt: nil, updatedAt: now(), deleted: false))
        }
        if pushNotes.count > SyncProtocol.maxBatch { pushNotes = Array(pushNotes.prefix(SyncProtocol.maxBatch)) }
        var pushPins = plan.pushPins
        if pushPins.count > SyncProtocol.maxBatch { pushPins = Array(pushPins.prefix(SyncProtocol.maxBatch)) }

        var pushed = 0
        var rejected: [String] = []
        if !pushNotes.isEmpty || !pushPins.isEmpty {
            let req = SyncPushRequest(deviceId: state.deviceId, notes: pushNotes, pins: pushPins)
            let resp = try await client.push(req)
            for r in resp.notes {
                switch r.status {
                case "applied":
                    // 新推上去的笔记在 state.notes 里还没有条目，不能 guard 掉：否则 rev 永远记不成，
                    // 之后本地删了它就会被当成「本地从来没有过」而拉回来复活
                    if let n = pushNotes.first(where: { $0.noteId == r.noteId }), let rev = r.rev {
                        state.notes[r.noteId] = SyncNoteState(rev: rev,
                                                              sha256: n.deleted ? "" : SyncHash.sha256(n.content),
                                                              deleted: n.deleted, updatedAt: n.updatedAt)
                    }
                    // 自己推上去的变更不会出现在自己的拉取里，maxSeqSeen 只能从这里跟上
                    if let seq = r.seq { state.maxSeqSeen = max(state.maxSeqSeen, seq) }
                    pushed += 1
                case "conflict" where r.serverNote == nil:
                    // 服务端根本没有这篇（它从备份恢复过）：把 rev 归零，下一轮当新笔记重推。
                    // 不归零的话每次都带着 baseRev>0 被拒，这篇永远同步不上去
                    if var st = state.notes[r.noteId], pushNotes.contains(where: { $0.noteId == r.noteId }) {
                        st.rev = 0
                        state.notes[r.noteId] = st
                    }
                case "conflict":
                    // 服务端有了更新的版本：下一轮拉下来时本地仍是 dirty，会走冲突副本路径
                    break
                default:
                    if let m = r.message, !m.isEmpty { rejected.append("\(r.noteId)：\(m)") }
                }
            }
            for r in resp.pins {
                guard r.status == "applied" else {
                    if let m = r.message, !m.isEmpty { rejected.append("\(r.noteId)：\(m)") }
                    continue
                }
                if let p = pushPins.first(where: { $0.noteId == r.noteId }) {
                    state.pins[r.noteId] = SyncPinState(pinned: p.pinned, updatedAt: p.updatedAt)
                    if let seq = r.seq { state.maxSeqSeen = max(state.maxSeqSeen, seq) }
                    pushed += 1
                }
            }
            try saveState()
        }

        var summary = plan.summary
        if pushed > 0 { summary += "（已推 \(pushed) 项）" }
        if !rejected.isEmpty { summary += "（\(rejected.count) 项被服务器拒绝：\(rejected[0])）" }
        return SyncRunResult(ok: true, summary: summary, error: nil)
    }

}
