// 真·端到端：真实 NoteStore（临时目录）+ 真实 SyncCoordinator + 真实 SyncClient → 真实服务器
// 用法：SHANJI_E2E_URL=https://… SHANJI_E2E_TOKEN=… run-e2e
// 只碰 noteId 以 e2e- 开头的笔记；结束后以墓碑删掉。
import Foundation

@MainActor
func mainE2E() async throws {
    let fm = FileManager.default
    guard let urlStr = ProcessInfo.processInfo.environment["SHANJI_E2E_URL"], let url = URL(string: urlStr),
          let token = ProcessInfo.processInfo.environment["SHANJI_E2E_TOKEN"], token.count == 64 else {
        print("需要 SHANJI_E2E_URL 和 SHANJI_E2E_TOKEN"); exit(2)
    }
    let dir = fm.temporaryDirectory.appendingPathComponent("shanji-e2e-\(UUID().uuidString)", isDirectory: true)
    try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    // 不注入 UserDefaults 的 suite 会写到真实 preferences；用一个一次性 suite
    let suite = "shanji.e2e.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!; defer { defaults.removePersistentDomain(forName: suite) }
    let store = NoteStore(directory: dir, defaults: defaults)
    store.showsSaveFailureAlert = false
    store.trashHandler = { u in try fm.removeItem(at: u) }
    let client = SyncClient(baseURL: url, token: token)
    let coord = try! SyncCoordinator(store: store, client: client, stateURL: dir.appendingPathComponent(".shanji-sync.json"), deviceId: "e2e-mac")

    var failures = 0
    func ck(_ ok: Bool, _ name: String) { print((ok ? "  ✓ " : "  ❌ ") + name); if !ok { failures += 1 } }
    func content(_ id: String) -> String? { store.syncNoteURLs()?[id].flatMap { try? store.readNoteFile($0) } }

    print("1. 测试连接")
    let t = await client.testConnection()
    ck(t.hasPrefix("连接正常"), "health：\(t)")

    // 用一个 ULID 风格的新 ID 直接写到库文件，再让协调器把它推上去
    print("2. 本地新建（固定 noteId）→ 推")
    let id = "e2e-" + UUID().uuidString.prefix(8).lowercased()
    _ = store.createNote(titled: "端到端测试")
    // createNote 用的是随机 ID；为了可控，把欢迎笔记之外的第一篇改成我们指定的 ID：
    // 直接用 syncWrite 的路径新建一篇指定 ID 的
    try! store.syncWrite(content: "端到端测试\n从 Mac 推上去\n", noteId: id, fileName: "端到端测试-e2e", createdAt: nil)
    var r = await coord.runOnce()
    ck(r.ok, "第一轮：\(r.error ?? r.summary)")
    let afterPush = try await client.changes(since: 0)
    ck(afterPush.notes.contains { $0.noteId == id && $0.content == "端到端测试\n从 Mac 推上去\n" && $0.rev == 1 }, "服务器上有了这篇，rev=1")

    print("3. 服务端被另一端改 → 拉下来")
    var req = URLRequest(url: url.appendingPathComponent("api/v1/push"))
    req.httpMethod = "POST"; req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let other = SyncPushRequest(deviceId: "e2e-other", notes: [SyncPushNote(noteId: id, baseRev: 1, content: "端到端测试\n服务端改的\n", createdAt: nil, updatedAt: 1_760_000_500_000, deleted: false)], pins: [SyncPushPin(noteId: id, pinned: true, updatedAt: 1_760_000_500_000)])
    req.httpBody = try! JSONEncoder().encode(other)
    let (data, resp) = try! await URLSession.shared.data(for: req)
    ck((resp as! HTTPURLResponse).statusCode == 200 && (try! JSONDecoder().decode(SyncPushResponse.self, from: data)).notes.first?.status == "applied", "模拟另一端改了正文并置顶")
    r = await coord.runOnce()
    ck(r.ok && content(id) == "端到端测试\n服务端改的\n", "Mac 拉下了服务端的改动")
    ck(store.isPinned(id), "置顶也同步过来了")

    print("2b. 连改两次，中间各同步一轮：第二次不能被本机刚推的那条判成冲突")
    try! store.syncWrite(content: "端到端测试\nMac 第一次改\n", noteId: id, fileName: "x", createdAt: nil)
    r = await coord.runOnce()
    ck(r.ok, "改一次后推上去：\(r.error ?? r.summary)")
    try! store.syncWrite(content: "端到端测试\nMac 第二次改\n", noteId: id, fileName: "x", createdAt: nil)
    r = await coord.runOnce()
    ck(r.ok, "再改一次后推上去：\(r.error ?? r.summary)")
    let afterTwice = try await client.changes(since: 0)
    ck(afterTwice.notes.contains { $0.noteId == id && $0.content == "端到端测试\nMac 第二次改\n" && $0.rev == 4 },
       "服务端是第二次的内容，rev=4：\(afterTwice.notes.filter { $0.noteId == id }.map { "rev \($0.rev) deleted=\($0.deleted)" })")
    ck(content(id) == "端到端测试\nMac 第二次改\n", "本体就是第二次的内容，没有被回退")
    ck(!store.notes.contains { $0.title.contains("冲突副本") }, "没有产生冲突副本")

    print("4. 冲突：Mac 改、服务端也改")
    // Mac 改本地（直接写文件，模拟保存）
    try! store.syncWrite(content: "端到端测试\nMac 离线改的\n", noteId: id, fileName: "x", createdAt: nil)
    // 服务端被另一端改（baseRev=4）
    req.httpBody = try! JSONEncoder().encode(SyncPushRequest(deviceId: "e2e-other", notes: [SyncPushNote(noteId: id, baseRev: 4, content: "端到端测试\n服务端又改的\n", createdAt: nil, updatedAt: 1_760_001_000_000, deleted: false)], pins: []))
    _ = try! await URLSession.shared.data(for: req)
    r = await coord.runOnce()
    ck(r.ok, "冲突轮：\(r.error ?? r.summary)")
    ck(content(id) == "端到端测试\n服务端又改的\n", "本体接了服务端版本")
    let copy = store.notes.first { $0.title.contains("冲突副本") }?.id
    ck(copy != nil && content(copy!) == "端到端测试（冲突副本）\nMac 离线改的\n", "Mac 的版本另存为冲突副本")
    let afterConflict = try await client.changes(since: 0)
    ck(afterConflict.notes.contains { $0.noteId == copy ?? "" }, "冲突副本推到了服务器")

    print("5. 清理：删掉 e2e- 的笔记（本地删 → 推墓碑）")
    if let c = copy { try? store.syncTrash(noteId: c) }
    try? store.syncTrash(noteId: id)
    r = await coord.runOnce()
    ck(r.ok, "清理轮：\(r.error ?? r.summary)")
    let final = try await client.changes(since: 0)
    let e2e = final.notes.filter { $0.noteId.hasPrefix("e2e-") || $0.noteId == copy }
    ck(e2e.allSatisfy { $0.deleted }, "服务器上 e2e- 的笔记都成了墓碑：\(e2e.map { "\($0.noteId)=\($0.deleted)" })")

    print(failures == 0 ? "✅ 真·端到端通过" : "❌ \(failures) 项失败")
    exit(failures == 0 ? 0 : 1)
}

@main
struct RunE2E {
    @MainActor
    static func main() async {
        do { try await mainE2E() } catch { print("❌ 端到端测试异常：\(error)"); exit(1) }
    }
}
