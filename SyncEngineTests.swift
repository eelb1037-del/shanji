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
