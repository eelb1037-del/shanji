import Foundation

/// 同步计划（SyncPlanner.compute）的测试。纯逻辑：不碰磁盘、不碰网络。
/// 按状态矩阵逐格覆盖，再加冲突、幂等重试、置顶 LWW。
extension RunTests {
    static func syncPlannerTests(check: (Bool, String) -> Void, log: (String) -> Void) {
        log("\n=== 同步计划（macOS ↔ 服务端）")
        let now: Int64 = 1_760_000_100_000
        let h = SyncHash.sha256
        func state(_ notes: [String: SyncNoteState], pins: [String: SyncPinState] = [:], cursor: Int = 0) -> SyncStateFile {
            SyncStateFile(schemaVersion: 1, deviceId: "dev-test", cursor: cursor, notes: notes, pins: pins)
        }
        func ns(rev: Int, hash: String, deleted: Bool = false, updatedAt: Int64 = 1) -> SyncNoteState {
            SyncNoteState(rev: rev, sha256: hash, deleted: deleted, updatedAt: updatedAt)
        }
        func snap(files: [String: String] = [:], contents: [String: String], pins: [String: Int64] = [:], unsaved: Set<String> = []) -> SyncLocalSnapshot {
            SyncLocalSnapshot(files: files, hashes: contents.mapValues(h), pins: pins, unsavedDraftIds: unsaved)
        }
        func remote(_ id: String, rev: Int, content: String, deleted: Bool = false, updatedAt: Int64 = 1) -> SyncRemoteNote {
            SyncRemoteNote(noteId: id, rev: rev, seq: rev, content: content, createdAt: nil, updatedAt: updatedAt, deleted: deleted, deletedAt: deleted ? updatedAt : nil)
        }
        func rpin(_ id: String, _ pinned: Bool, _ t: Int64) -> SyncRemotePin {
            SyncRemotePin(noteId: id, pinned: pinned, updatedAt: t, seq: 0)
        }
        func plan(_ s: SyncLocalSnapshot, _ rn: [SyncRemoteNote] = [], _ rp: [SyncRemotePin] = [], _ st: SyncStateFile = state([:])) -> SyncPlan {
            SyncPlanner.compute(snapshot: s, remoteNotes: rn, remotePins: rp, state: st, cursor: 7, now: now)
        }

        // ---- 本地新建 / 改过，远端没提：推 ----
        do {
            let p = plan(snap(contents: ["a": "新笔记"]))
            check(p.actions["a"] == .pushLocal, "新建的本地笔记被标为推送")
            check(p.pushIds == ["a"], "pushIds 只有 a")
        }
        do {
            let st = state(["a": ns(rev: 2, hash: h("旧"))])
            let p = plan(snap(contents: ["a": "新"]), [], [], st)
            check(p.actions["a"] == .pushLocal, "本地内容变了（哈希≠上次确认）→ 推送")
            check(p.states["a"]?.rev == 2, "推送前 rev 保持 2（执行层按 baseRev=2 推）")
        }
        do {
            let st = state(["a": ns(rev: 2, hash: h("一样"))])
            let p = plan(snap(contents: ["a": "一样"]), [], [], st)
            check(p.actions["a"] == nil, "本地没变、远端没提 → 不做任何事")
            check(p.summary == "已是最新", "汇总：已是最新")
        }

        // ---- 本地删了，远端没提：推删除 ----
        do {
            let st = state(["a": ns(rev: 3, hash: h("被删的内容"))])
            let p = plan(snap(contents: [:]), [], [], st)
            check(p.actions["a"] == .pushDelete, "本地删了 → 推删除")
            check(p.states["a"]?.deleted == true && p.states["a"]?.updatedAt == now, "状态记成墓碑，时间是本地删除时间")
        }
        do {
            // 服务端早就是墓碑、本地也没有：不再推
            let st = state(["a": ns(rev: 3, hash: "", deleted: true)])
            let p = plan(snap(contents: [:]), [], [], st)
            check(p.actions["a"] == nil, "两边都已删（墓碑）→ 不动")
        }

        // ---- 远端有正文 ----
        do {
            let p = plan(snap(contents: [:]), [remote("a", rev: 1, content: "来自服务端")])
            check(p.actions["a"] == .writeRemote(content: "来自服务端", preferFile: nil, createdAt: nil), "本地没有 → 拉下来，文件名由执行层定")
            check(p.states["a"] == ns(rev: 1, hash: h("来自服务端"), updatedAt: 1), "状态对齐到远端 rev")
            check(p.writeIds == ["a"], "writeIds")
        }
        do {
            let st = state(["a": ns(rev: 1, hash: h("旧"))])
            let p = plan(snap(files: ["a": "a.md"], contents: ["a": "旧"]), [remote("a", rev: 2, content: "新")], [], st)
            check(p.actions["a"] == .writeRemote(content: "新", preferFile: "a.md", createdAt: nil), "本地没改 → 接受远端，沿用原文件名")
            check(p.states["a"]?.rev == 2, "rev 快进到 2")
        }
        do {
            // 另一台推了和我本地一样的内容：不能当冲突
            let st = state(["a": ns(rev: 1, hash: h("旧"))])
            let p = plan(snap(contents: ["a": "相同"]), [remote("a", rev: 2, content: "相同")], [], st)
            check(p.actions["a"] == nil && p.conflicts.isEmpty, "两边改成了相同内容 → 不冲突，只快进 rev")
            check(p.states["a"] == ns(rev: 2, hash: h("相同")), "rev 快进")
        }
        do {
            // 幂等重试：上次推成功了但没收到响应，状态还停在 rev 1 + 新内容
            let st = state(["a": ns(rev: 1, hash: h("旧"))])
            var s = snap(contents: ["a": "我推的"]); s.hashes["a"] = h("我推的")
            let p = plan(s, [remote("a", rev: 2, content: "我推的")], [], st)
            check(p.actions["a"] == nil, "重推同样的内容被服务端回放成远端变更 → 本地不动")
            // 但如果状态里 rev 已经是 2 且哈希一致，也不该重复写
            let st2 = state(["a": ns(rev: 2, hash: h("我推的"))])
            let p2 = plan(s, [remote("a", rev: 2, content: "我推的")], [], st2)
            check(p2.actions["a"] == nil, "rev 和内容都已对齐 → 什么都不做")
        }
        do {
            // 服务端删过（墓碑 rev 2），本地又有内容：视为本地恢复，推上去
            let st = state(["a": ns(rev: 2, hash: "", deleted: true)])
            let p = plan(snap(contents: ["a": "恢复的内容"]), [], [], st)
            check(p.actions["a"] == .pushLocal, "本地有内容、服务端是墓碑、远端没提 → 推上去恢复")
        }

        // ---- 冲突：两边都改了且不同 ----
        do {
            let st = state(["a": ns(rev: 1, hash: h("旧"))])
            let p = plan(snap(files: ["a": "a.md"], contents: ["a": "我改的"]), [remote("a", rev: 2, content: "他改的")], [], st)
            check(p.actions["a"] == .conflictThenWriteRemote(content: "他改的", preferFile: "a.md", createdAt: nil), "两边都改 → 本体接远端，本地另存")
            check(p.conflictIds == ["a"], "登记为冲突")
            check(p.states["a"] == ns(rev: 2, hash: h("他改的")), "本体状态对齐远端")
            check(p.summary.contains("1 篇冲突已另存"), "汇总提到冲突：\(p.summary)")
        }
        do {
            // 远端删了、本地改了：本地另存，本体删
            let st = state(["a": ns(rev: 1, hash: h("旧"))])
            let p = plan(snap(contents: ["a": "我改的"]), [remote("a", rev: 2, content: "", deleted: true)], [], st)
            check(p.actions["a"] == .conflictThenTrash, "远端删、本地改 → 另存后本体删除")
            check(p.conflictIds == ["a"] && p.trashIds == ["a"], "既登记冲突又进 trashIds")
        }
        do {
            // 正在编辑（有未保存草稿）的笔记远端来了更新：仍是冲突路径，但执行层不会动它的磁盘文件
            let st = state(["a": ns(rev: 1, hash: h("旧"))])
            let p = plan(snap(files: ["a": "a.md"], contents: ["a": "旧"], unsaved: ["a"]), [remote("a", rev: 2, content: "远端新")], [], st)
            check(p.actions["a"] == .writeRemote(content: "远端新", preferFile: "a.md", createdAt: nil), "磁盘内容没变（只有内存草稿变了）→ 按接受远端处理；草稿保护由执行层负责")
        }

        // ---- 连改两次：本机上一轮推上去的回声不算远端改动 ----
        // 推送后 cursor 不前移，下一轮 changes 会把本机刚推的那条原样拉回来。以前它被当成「远端也改了」，
        // 第二次编辑就被另存成冲突副本、本体回退到第一次的内容
        do {
            let st = state(["a": ns(rev: 3, hash: h("第一次改"))])
            let p = plan(snap(contents: ["a": "第二次改"]), [remote("a", rev: 3, content: "第一次改")], [], st)
            check(p.actions["a"] == .pushLocal, "自己的回声（rev 3 = 已确认的 rev 3）→ 照样推本地的新内容；实际：\(String(describing: p.actions["a"]))")
            check(p.conflictIds.isEmpty, "不产生冲突副本")
            check(p.states["a"]?.rev == 3, "推送前 rev 保持 3")
            let q = plan(snap(contents: ["a": "第一次改"]), [remote("a", rev: 3, content: "第一次改")], [], st)
            check(q.actions["a"] == nil, "本地没改 + 回声 → 什么都不做")
            let r = plan(snap(contents: ["a": "第二次改"]), [remote("a", rev: 4, content: "别人的")], [], st)
            check(r.actions["a"] == .conflictThenWriteRemote(content: "别人的", preferFile: nil, createdAt: nil), "远端 rev 确实更新了才是真的冲突")
            let s = plan(snap(contents: [:]), [remote("a", rev: 3, content: "第一次改")], [], st)
            check(s.actions["a"] == .pushDelete, "本地删了 + 回声 → 推墓碑（原来靠专门的一格，现在由同一条规则覆盖）")
        }

        // ---- 远端删除 ----
        do {
            let st = state(["a": ns(rev: 1, hash: h("旧"))])
            let p = plan(snap(contents: ["a": "旧"]), [remote("a", rev: 2, content: "", deleted: true)], [], st)
            check(p.actions["a"] == .trashLocal, "本地没改 → 接受删除（进废纸篓）")
            check(p.trashIds == ["a"] && p.states["a"]?.deleted == true, "状态是墓碑")
        }
        do {
            let p = plan(snap(contents: [:]), [remote("a", rev: 2, content: "", deleted: true)])
            check(p.actions["a"] == nil && p.states["a"]?.deleted == true, "本地本来就没有 → 只记墓碑，不进 trash")
        }

        // ---- 置顶 ----
        do {
            let p = plan(snap(contents: ["a": "x"], pins: ["a": 500]))
            check(p.pushPins == [SyncPushPin(noteId: "a", pinned: true, updatedAt: 500)], "本地新置顶、远端没提 → 推")
            check(p.pinStates["a"] == SyncPinState(pinned: true, updatedAt: 500), "置顶状态对齐")
        }
        do {
            let p = plan(snap(contents: ["a": "x"]), [], [rpin("a", true, 900)])
            check(p.applyPins == ["a": true] && p.pushPins.isEmpty, "远端置顶、本地没动 → 接受")
            check(p.pinStates["a"] == SyncPinState(pinned: true, updatedAt: 900), "置顶状态对齐远端")
        }
        do {
            // 两边都动了置顶，本地时间更新：本地赢
            let st = state(["a": ns(rev: 1, hash: h("x"))], pins: ["a": SyncPinState(pinned: true, updatedAt: 500)])
            let p = plan(snap(contents: ["a": "x"], pins: [:]), [], [rpin("a", true, 700)], st)
            check(p.pushPins == [SyncPushPin(noteId: "a", pinned: false, updatedAt: now)], "本地取消了置顶（磁盘上已不在 pins 里）→ 推「未置顶」，时间用 now")
        }
        do {
            // 远端时间更新：远端赢
            let st = state(["a": ns(rev: 1, hash: h("x"))], pins: ["a": SyncPinState(pinned: true, updatedAt: 500)])
            let p = plan(snap(contents: ["a": "x"], pins: ["a": 500]), [], [rpin("a", false, 999)], st)
            check(p.applyPins == ["a": false] && p.pushPins.isEmpty, "远端取消置顶且更新 → 接受")
        }
        do {
            let st = state(["a": ns(rev: 1, hash: h("x"))], pins: ["a": SyncPinState(pinned: true, updatedAt: 500)])
            let p = plan(snap(contents: ["a": "x"], pins: ["a": 500]), [], [rpin("a", true, 999)], st)
            check(p.applyPins.isEmpty && p.pushPins.isEmpty && p.pinStates["a"]?.updatedAt == 999, "两边都是置顶 → 只对齐时间，不推不写")
        }

        // ---- 文件名与冲突副本标题 ----
        check(SyncPlanner.fileName(for: "会议纪要\n正文", fallback: "未命名") == "会议纪要", "文件名取首行")
        check(SyncPlanner.fileName(for: "a/b:c*d?e", fallback: "未命名") == "a-b-c-d-e", "文件名去掉非法字符")
        check(SyncPlanner.fileName(for: "#标签 另一端改的", fallback: "未命名") == "-标签 另一端改的", "文件名里的 # 被替换成 -（和 NoteStore 的文件名规则一致：只去行尾标签，# 本身是非法字符）；实际：\(SyncPlanner.fileName(for: "#标签 另一端改的", fallback: "未命名"))")
        check(SyncPlanner.fileName(for: "", fallback: "未命名") == "未命名", "空内容用 fallback")
        check(SyncPlanner.conflictContent(from: "标题\n正文") == "标题（冲突副本）\n正文", "冲突副本在首行标题后加后缀")
        check(SyncHash.sha256("a\r\nb\rc") == SyncHash.sha256("a\nb\nc"), "CRLF / CR / LF 归一后哈希一致（与服务端同规则）")
        check(SyncHash.sha256("x") != SyncHash.sha256("y"), "不同内容哈希不同")
    }
}

// MARK: - 协调器端到端：真实 NoteStore（临时目录）+ 内存里忠实于 store.mjs 语义的模拟服务端

extension RunTests {
    /// 内存里的服务端。乐观锁、删除墓碑、幂等重试、置顶 LWW、变更流「每条目只留最新」都和 store.mjs 一致
    final class FakeServer {
        struct Row { var rev: Int; var content: String; var deleted: Bool; var createdAt: Int64?; var updatedAt: Int64; var seq: Int }
        struct Pin { var pinned: Bool; var updatedAt: Int64; var seq: Int }
        var rows: [String: Row] = [:]
        var pins: [String: Pin] = [:]
        var seq = 0
        var pushes: [SyncPushRequest] = []
        var failing = false

        private func remote(_ id: String) -> SyncRemoteNote {
            let r = rows[id]!
            return SyncRemoteNote(noteId: id, rev: r.rev, seq: r.seq, content: r.deleted ? "" : r.content,
                                  createdAt: r.createdAt, updatedAt: r.updatedAt, deleted: r.deleted, deletedAt: r.deleted ? r.updatedAt : nil)
        }
        func otherDevice(_ id: String, content: String, at t: Int64) {
            seq += 1
            rows[id] = Row(rev: (rows[id]?.rev ?? 0) + 1, content: content, deleted: false, createdAt: rows[id]?.createdAt ?? t, updatedAt: t, seq: seq)
        }
        func otherDeviceDelete(_ id: String, at t: Int64) {
            seq += 1
            rows[id] = Row(rev: (rows[id]?.rev ?? 0) + 1, content: "", deleted: true, createdAt: rows[id]?.createdAt, updatedAt: t, seq: seq)
        }
        func otherDevicePin(_ id: String, _ on: Bool, at t: Int64) {
            seq += 1
            pins[id] = Pin(pinned: on, updatedAt: t, seq: seq)
        }
        func changes(since: Int) -> SyncChangesResponse {
            let notes = rows.filter { $0.value.seq > since }.map { remote($0.key) }.sorted { $0.seq < $1.seq }
            let pinsOut = pins.filter { $0.value.seq > since }
                .map { SyncRemotePin(noteId: $0.key, pinned: $0.value.pinned, updatedAt: $0.value.updatedAt, seq: $0.value.seq) }
                .sorted { $0.seq < $1.seq }
            return SyncChangesResponse(ok: true, cursor: seq, hasMore: false, notes: notes, pins: pinsOut)
        }
        func push(_ req: SyncPushRequest) -> SyncPushResponse {
            pushes.append(req)
            var outNotes: [SyncPushResultNote] = []
            for n in req.notes {
                let existing = rows[n.noteId]
                if existing == nil {
                    if n.baseRev != 0 {
                        outNotes.append(.init(status: "conflict", noteId: n.noteId, rev: nil, seq: nil, serverNote: nil, message: nil)); continue
                    }
                    seq += 1
                    rows[n.noteId] = Row(rev: 1, content: n.deleted ? "" : n.content, deleted: n.deleted, createdAt: n.createdAt, updatedAt: n.updatedAt, seq: seq)
                    outNotes.append(.init(status: "applied", noteId: n.noteId, rev: 1, seq: seq, serverNote: nil, message: nil))
                } else if existing!.rev == n.baseRev {
                    seq += 1
                    rows[n.noteId] = Row(rev: n.baseRev + 1, content: n.deleted ? "" : n.content, deleted: n.deleted,
                                         createdAt: n.createdAt ?? existing!.createdAt, updatedAt: n.updatedAt, seq: seq)
                    outNotes.append(.init(status: "applied", noteId: n.noteId, rev: n.baseRev + 1, seq: seq, serverNote: nil, message: nil))
                } else if existing!.deleted == n.deleted && (n.deleted || existing!.content == n.content) {
                    outNotes.append(.init(status: "applied", noteId: n.noteId, rev: existing!.rev, seq: existing!.seq, serverNote: nil, message: nil))
                } else {
                    outNotes.append(.init(status: "conflict", noteId: n.noteId, rev: nil, seq: nil, serverNote: remote(n.noteId), message: nil))
                }
            }
            var outPins: [SyncPushResultPin] = []
            for p in req.pins {
                let e = pins[p.noteId]
                if let e, p.updatedAt < e.updatedAt || (p.updatedAt == e.updatedAt && !p.pinned) {
                    outPins.append(.init(status: "applied", noteId: p.noteId, pinned: e.pinned, updatedAt: e.updatedAt, seq: e.seq, message: nil))
                } else if let e, e.pinned == p.pinned && e.updatedAt == p.updatedAt {
                    outPins.append(.init(status: "applied", noteId: p.noteId, pinned: e.pinned, updatedAt: e.updatedAt, seq: e.seq, message: nil))
                } else {
                    seq += 1
                    pins[p.noteId] = Pin(pinned: p.pinned, updatedAt: p.updatedAt, seq: seq)
                    outPins.append(.init(status: "applied", noteId: p.noteId, pinned: p.pinned, updatedAt: p.updatedAt, seq: seq, message: nil))
                }
            }
            return SyncPushResponse(ok: true, notes: outNotes, pins: outPins)
        }
    }

    struct SyncHealthBody: Encodable { let ok: Bool; let protocolVersion: Int; let cursor: Int; let noteCount: Int }

    static func wire(_ client: SyncClient, to server: FakeServer) {
        client.interceptor = { req in
            if server.failing { return (503, Data(#"{"ok":false,"error":"down"}"#.utf8)) }
            let url = req.url!
            if url.path.hasSuffix("/api/v1/health") {
                let count = server.rows.values.filter { !$0.deleted }.count
                return (200, try! JSONEncoder().encode(SyncHealthBody(ok: true, protocolVersion: 1, cursor: server.seq, noteCount: count)))
            }
            if url.path.hasSuffix("/api/v1/changes") {
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)!
                let since = Int(comps.queryItems?.first(where: { $0.name == "since" })?.value ?? "0") ?? 0
                return (200, try! JSONEncoder().encode(server.changes(since: since)))
            }
            if url.path.hasSuffix("/api/v1/push") {
                let push = try! JSONDecoder().decode(SyncPushRequest.self, from: req.httpBody ?? Data())
                return (200, try! JSONEncoder().encode(server.push(push)))
            }
            return (404, Data())
        }
    }

    @MainActor
    static func syncCoordinatorTests(check: (Bool, String) -> Void, log: (String) -> Void) {
        log("\n=== 同步协调器（真实 NoteStore + 模拟服务端）")
        let fm = FileManager.default
        var clock: Int64 = 1_760_000_000_000
        func tempDir() -> URL {
            let d = fm.temporaryDirectory.appendingPathComponent("shanji-sync-\(UUID().uuidString)", isDirectory: true)
            try! fm.createDirectory(at: d, withIntermediateDirectories: true)
            return d
        }
        func makeStore(_ dir: URL) -> NoteStore {
            let s = NoteStore(directory: dir, defaults: MemoryDefaults())
            s.showsSaveFailureAlert = false
            s.trashHandler = { url in try fm.removeItem(at: url) }
            return s
        }
        func makeCoordinator(_ store: NoteStore, _ server: FakeServer) -> SyncCoordinator {
            let client = SyncClient(baseURL: URL(string: "https://sync.example")!, token: String(repeating: "a", count: 64))
            wire(client, to: server)
            let c = try! SyncCoordinator(store: store, client: client,
                                         stateURL: store.syncFolder.appendingPathComponent(".shanji-sync.json"), deviceId: "mac-test")
            c.now = { clock }
            return c
        }
        func content(_ store: NoteStore, _ id: String) -> String? {
            guard let url = store.syncNoteURLs()?[id] else { return nil }
            return try? store.readNoteFile(url)
        }
        func note(_ store: NoteStore, titled title: String) -> String? { store.notes.first { $0.title == title }?.id }
        /// 新建一篇、写内容、保存
        func write(_ store: NoteStore, _ title: String, _ body: String) -> String? {
            _ = store.createNote(titled: title)
            guard let id = note(store, titled: title) else { return nil }
            store.select(id); store.draft = "\(title)\n\(body)\n"; _ = store.saveNow(id: id)
            return id
        }
        /// 在主线程上等一轮同步跑完：泵 RunLoop 让 @MainActor 的 Task 能执行（不能用 semaphore 阻塞主线程，会死锁）
        func run(_ c: SyncCoordinator) -> SyncRunResult {
            var result: SyncRunResult?
            Task { @MainActor in result = await c.runOnce() }
            let deadline = Date().addingTimeInterval(10)
            while result == nil && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            }
            return result ?? SyncRunResult(ok: false, summary: "超时", error: "测试等了 10 秒同步没结束")
        }

        // 1. 本地新建 → 推上去；另一台设备改 → 拉下来
        do {
            let dir = tempDir(); defer { try? fm.removeItem(at: dir) }
            let store = makeStore(dir); let server = FakeServer(); let c = makeCoordinator(store, server)
            let id = write(store, "我的新笔记", "第一行")!
            let r = run(c)
            check(r.ok, "第一轮成功：\(r.error ?? r.summary)")
            check(server.rows[id]?.content == "我的新笔记\n第一行\n" && server.rows[id]?.rev == 1, "本地新建的笔记推到服务端，rev=1")
            clock += 1000
            server.otherDevice(id, content: "我的新笔记\n鸿蒙改的\n", at: clock)
            let pushesBefore = server.pushes.count
            let r2 = run(c)
            check(server.pushes.count == pushesBefore, "只拉不推：这一轮没有新的 push")
            check(r2.ok && content(store, id) == "我的新笔记\n鸿蒙改的\n", "鸿蒙的改动拉下来写进了本地文件")
            check(c.state.notes[id]?.rev == 2, "本地状态 rev 对齐到 2")
        }

        // 1b. 连改两次，中间各同步一轮：第二轮拉到的是本机自己刚推的那条，不能当成远端改动
        //     （以前会把第二次编辑另存成冲突副本、本体回退到第一次的内容——正常打字就会撞上）
        do {
            let dir = tempDir(); defer { try? fm.removeItem(at: dir) }
            let store = makeStore(dir); let server = FakeServer(); let c = makeCoordinator(store, server)
            let id = write(store, "日记", "第一次写")!
            check(run(c).ok, "第一轮推上去")
            store.select(id); store.draft = "日记\n第二次写\n"; _ = store.saveNow(id: id)
            let r = run(c)
            check(r.ok, "第二轮成功：\(r.error ?? r.summary)")
            check(content(store, id) == "日记\n第二次写\n", "本体就是第二次的内容，没有被回退")
            check(note(store, titled: "日记（冲突副本）") == nil, "没有产生冲突副本")
            check(server.rows[id]?.content == "日记\n第二次写\n" && server.rows[id]?.rev == 2, "服务端是第二次的内容，rev=2")
            check(r.summary == "推送 1 项（已推 1 项）", "汇总只有推送：\(r.summary)")
            // 第三轮：回声已经被上一轮的 cursor 越过，什么都不做
            let r3 = run(c)
            check(r3.ok && r3.summary == "已是最新", "第三轮已是最新：\(r3.summary)")
        }

        // 2. 两端离线各改一次 → 冲突副本，零丢字
        do {
            let dir = tempDir(); defer { try? fm.removeItem(at: dir) }
            let store = makeStore(dir); let server = FakeServer(); let c = makeCoordinator(store, server)
            let id = write(store, "共享笔记", "初始")!
            _ = run(c)
            clock += 1000
            server.otherDevice(id, content: "共享笔记\n鸿蒙改的\n", at: clock)
            store.select(id); store.draft = "共享笔记\nMac 改的\n"; _ = store.saveNow(id: id)
            let r = run(c)
            check(r.ok, "冲突轮成功：\(r.error ?? r.summary)")
            check(content(store, id) == "共享笔记\n鸿蒙改的\n", "本体接了远端版本")
            let copyId = note(store, titled: "共享笔记（冲突副本）")
            check(copyId != nil && content(store, copyId!) == "共享笔记（冲突副本）\nMac 改的\n", "本地版本另存成冲突副本，内容一字不丢")
            check(server.rows[copyId!]?.content == "共享笔记（冲突副本）\nMac 改的\n", "冲突副本推到了服务端（鸿蒙也能看到）")
        }

        // 3. 远端删除 → 本地没了；本地删除 → 服务端墓碑
        do {
            let dir = tempDir(); defer { try? fm.removeItem(at: dir) }
            let store = makeStore(dir); let server = FakeServer(); let c = makeCoordinator(store, server)
            let a = write(store, "要被鸿蒙删的", "x")!
            let b = write(store, "Mac 要删的", "y")!
            _ = run(c)
            clock += 1000
            server.otherDeviceDelete(a, at: clock)
            store.select(b); store.delete(id: b)
            let r = run(c)
            check(r.ok, "删除轮成功：\(r.error ?? r.summary)")
            check(content(store, a) == nil, "鸿蒙删的，本地也没了（a 的动作：\(String(describing: c.debugLastPlan?.actions[a]))）")
            check(server.rows[b]?.deleted == true, "Mac 删的，服务端是墓碑（b 的动作：\(String(describing: c.debugLastPlan?.actions[b]))；b 的状态：\(String(describing: c.state.notes[b]))；最后一次 push：\(String(describing: server.pushes.last?.notes.map { ($0.noteId, $0.deleted) }))）")
            check(c.state.notes[a]?.deleted == true && c.state.notes[b]?.deleted == true, "两边都是墓碑状态")
        }

        // 4. 断网时写，恢复后补推；期间本地写作不受影响
        do {
            let dir = tempDir(); defer { try? fm.removeItem(at: dir) }
            let store = makeStore(dir); let server = FakeServer(); let c = makeCoordinator(store, server)
            server.failing = true
            let id = write(store, "离线写的", "z")!
            let r1 = run(c)
            check(!r1.ok && r1.error != nil, "断网时同步报失败，不崩：\(r1.error ?? "")")
            check(content(store, id) == "离线写的\nz\n", "本地笔记完好")
            server.failing = false
            let r2 = run(c)
            check(r2.ok && server.rows[id] != nil, "恢复后补推上去")
        }

        // 5. 置顶双向
        do {
            let dir = tempDir(); defer { try? fm.removeItem(at: dir) }
            let store = makeStore(dir); let server = FakeServer(); let c = makeCoordinator(store, server)
            let id = write(store, "置顶测试", "p")!
            _ = run(c)
            clock += 1000
            server.otherDevicePin(id, true, at: clock)
            _ = run(c)
            check(store.isPinned(id) && c.state.pins[id]?.pinned == true, "鸿蒙置顶 → Mac 置顶")
            store.togglePin(id)
            clock += 1000
            _ = run(c)
            check(server.pins[id]?.pinned == false, "Mac 取消置顶 → 服务端也是未置顶")
        }

        // 6. 备份 ZIP 不包含同步状态
        do {
            let dir = tempDir(); defer { try? fm.removeItem(at: dir) }
            let store = makeStore(dir); let server = FakeServer(); let c = makeCoordinator(store, server)
            _ = write(store, "备份测试", "b")
            _ = run(c)
            let dest = dir.appendingPathComponent("闪记备份-test.zip")
            check(store.exportBackupSync(to: dest), "导出备份成功")
            // ZIP 的中央目录里文件名是明文存的：直接在字节里找，不依赖子进程的输出管道
            let zipBytes = (try? Data(contentsOf: dest)) ?? Data()
            let names = String(decoding: zipBytes, as: UTF8.self)
            check(!names.contains(".shanji-sync.json"), "备份 ZIP 不包含 .shanji-sync.json")
            check(names.contains("备份测试.md"), "备份里有笔记正文（确认确实读到了 ZIP 的目录）")
        }
    }
}
