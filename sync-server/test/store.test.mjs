import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { Store, isValidNoteId, normalizeContent, MAX_CONTENT_BYTES, SyncError } from '../store.mjs';

function freshStore() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'shanji-sync-'));
  const store = Store.open(path.join(dir, 'test.db'));
  return { store, file: path.join(dir, 'test.db'), dir };
}

// 追平 since 之后的所有变更，循环到 hasMore 为 false
function drain(store, since) {
  const notes = [];
  const pins = [];
  let cursor = since;
  for (let guard = 0; guard < 100; guard++) {
    const page = store.changesSince(cursor);
    notes.push(...page.notes);
    pins.push(...page.pins);
    cursor = page.cursor;
    if (!page.hasMore) return { cursor, notes, pins };
  }
  throw new Error('changes 分页没有收敛');
}

const note = (noteId, content, extra = {}) => ({ noteId, baseRev: 0, content, createdAt: 1760000000000, updatedAt: 1760000000001, ...extra });

test('新建：rev 从 1 起，seq 全局递增，health 的 cursor 和 noteCount 跟着走', () => {
  const { store } = freshStore();
  assert.deepEqual(store.health(), { ok: true, protocolVersion: 1, cursor: 0, noteCount: 0 });
  const a = store.applyNote(note('a', '第一篇'));
  const b = store.applyNote(note('b', '第二篇'));
  assert.deepEqual(a, { status: 'applied', noteId: 'a', rev: 1, seq: 1 });
  assert.deepEqual(b, { status: 'applied', noteId: 'b', rev: 1, seq: 2 });
  assert.deepEqual(store.health(), { ok: true, protocolVersion: 1, cursor: 2, noteCount: 2 });
  const all = drain(store, 0);
  assert.deepEqual(all.notes.map((n) => [n.noteId, n.rev, n.seq, n.content]), [['a', 1, 1, '第一篇'], ['b', 1, 2, '第二篇']]);
  assert.deepEqual(all.pins, []);
  assert.equal(all.cursor, 2);
});

test('更新：baseRev 等于服务端 rev 才能写，rev 加一、换新 seq，旧 seq 不再出现在变更流里', () => {
  const { store } = freshStore();
  store.applyNote(note('a', 'v1'));
  const r = store.applyNote(note('a', 'v2', { baseRev: 1 }));
  assert.deepEqual(r, { status: 'applied', noteId: 'a', rev: 2, seq: 2 });
  const all = drain(store, 0);
  // 只有该 noteId 最新的一行：a 的 seq 现在是 2
  assert.deepEqual(all.notes.map((n) => [n.noteId, n.rev, n.seq, n.content]), [['a', 2, 2, 'v2']]);
  // 从 1 开始追：只看到这次更新
  assert.deepEqual(drain(store, 1).notes.map((n) => n.content), ['v2']);
  // 从 2 开始追：什么都不用更新
  assert.deepEqual(drain(store, 2), { cursor: 2, notes: [], pins: [] });
});

test('乐观锁：服务端已有更新版本时拒绝覆盖，返回 conflict 和服务端那一份', () => {
  const { store } = freshStore();
  store.applyNote(note('a', 'v1'));
  store.applyNote(note('a', 'v2', { baseRev: 1 }));
  // 另一台设备还停在 rev 1，拿着 v2' 来推
  const r = store.applyNote(note('a', 'v2-另一台', { baseRev: 1 }));
  assert.equal(r.status, 'conflict');
  assert.equal(r.serverNote.rev, 2);
  assert.equal(r.serverNote.content, 'v2');
  // 服务端内容没被动
  assert.equal(store.getNote('a').content, 'v2');
  assert.equal(store.getNote('a').rev, 2);
});

test('幂等重试：断网后重推同样的内容不算冲突，返回当前 rev/seq，不产生新版本', () => {
  const { store } = freshStore();
  store.applyNote(note('a', 'v1'));
  store.applyNote(note('a', 'v2', { baseRev: 1 }));
  const before = store.health().cursor;
  // 第一次推送其实成功了但没收到响应，客户端重推 baseRev=1 + v2
  const again = store.applyNote(note('a', 'v2', { baseRev: 1 }));
  assert.deepEqual(again, { status: 'applied', noteId: 'a', rev: 2, seq: 2 });
  // baseRev=0 的新建重推同样内容也算幂等
  const againNew = store.applyNote(note('a', 'v2', { baseRev: 0 }));
  assert.equal(againNew.status, 'applied');
  assert.equal(againNew.rev, 2);
  // baseRev=0 但内容不同：才是真冲突（两台设备各自新建了同一个 ID 极少见，但规则要明确）
  const clashing = store.applyNote(note('a', '别的', { baseRev: 0 }));
  assert.equal(clashing.status, 'conflict');
  assert.equal(store.health().cursor, before, '幂等重试不产生新 seq');
});

test('CRLF 和 LF 当成同样的内容', () => {
  const { store } = freshStore();
  store.applyNote(note('a', '第一行\r\n第二行\r\n'));
  assert.equal(store.getNote('a').content, '第一行\n第二行\n');
  const r = store.applyNote(note('a', '第一行\n第二行\n', { baseRev: 0 }));
  assert.equal(r.status, 'applied', '只有换行符不同的重推是幂等的');
  assert.equal(normalizeContent('a\r\nb\rc\nd'), 'a\nb\nc\nd');
});

test('删除是软删除墓碑：正文清空、deleted 标记，另一台设备能从变更流看到', () => {
  const { store } = freshStore();
  store.applyNote(note('a', '内容'));
  const r = store.applyNote(note('a', '', { baseRev: 1, deleted: true, updatedAt: 1760000000500 }));
  assert.deepEqual(r, { status: 'applied', noteId: 'a', rev: 2, seq: 2 });
  const n = store.getNote('a');
  assert.equal(n.deleted, true);
  assert.equal(n.content, '');
  assert.equal(n.deletedAt, 1760000000500);
  assert.equal(store.health().noteCount, 0, '墓碑不计入笔记数');
  const all = drain(store, 1);
  assert.equal(all.notes[0].deleted, true);
});

test('删除的墓碑挡住旧内容复活：另一台设备之后推来 baseRev=0 的旧内容会被记成 conflict 吗——不，是幂等', () => {
  const { store } = freshStore();
  store.applyNote(note('a', '内容'));
  store.applyNote(note('a', '', { baseRev: 1, deleted: true }));
  // 另一台设备离线时新建了同名 ID？不：是它还没见过 a，拿 baseRev=0 推来旧内容
  const r = store.applyNote(note('a', '内容', { baseRev: 0 }));
  // 服务端是墓碑、客户端要新建：不算幂等（删除状态不同），拒绝
  assert.equal(r.status, 'conflict');
  assert.equal(r.serverNote.deleted, true);
});

test('恢复已删的笔记：带正确 baseRev 更新后 deleted 必须清掉、正文可读（曾经被悄悄吞掉）', () => {
  const { store } = freshStore();
  store.applyNote(note('a', 'v1'));
  store.applyNote(note('a', '', { baseRev: 1, deleted: true, updatedAt: 5 }));
  assert.equal(store.getNote('a').deleted, true);
  const r = store.applyNote(note('a', '恢复的内容', { baseRev: 2, deleted: false, updatedAt: 6 }));
  assert.equal(r.status, 'applied');
  assert.equal(r.rev, 3);
  const n = store.getNote('a');
  assert.equal(n.deleted, false, '不再是墓碑');
  assert.equal(n.deletedAt, null);
  assert.equal(n.content, '恢复的内容', '正文读得出来');
  assert.equal(store.health().noteCount, 1);
  // 变更流里其它设备看到的也是恢复后的正文
  const all = drain(store, 0);
  assert.equal(all.notes[0].deleted, false);
  assert.equal(all.notes[0].content, '恢复的内容');
});

test('删除一个服务端从没见过的 noteId 也记墓碑，之后的旧内容推不进来', () => {
  const { store } = freshStore();
  const r = store.applyNote(note('ghost', '', { baseRev: 0, deleted: true }));
  assert.equal(r.status, 'applied');
  assert.equal(store.getNote('ghost').deleted, true);
  assert.equal(store.applyNote(note('ghost', '迟到的旧内容')).status, 'conflict');
});

test('服务端没有这条但客户端带着 baseRev>0（服务端从备份恢复过）：返回 conflict + serverNote null，不悄悄重置 rev', () => {
  const { store } = freshStore();
  const r = store.applyNote(note('a', '内容', { baseRev: 3 }));
  assert.deepEqual(r, { status: 'conflict', noteId: 'a', serverNote: null });
  assert.equal(store.getNote('a'), null, '不能按新建写进去');
});

test('createdAt：新建时以客户端为准，之后传 null 保留已有值，传值则覆盖', () => {
  const { store } = freshStore();
  store.applyNote(note('a', 'v1', { createdAt: 1700000000000 }));
  store.applyNote(note('a', 'v2', { baseRev: 1, createdAt: null }));
  assert.equal(store.getNote('a').createdAt, 1700000000000);
  store.applyNote(note('a', 'v3', { baseRev: 2, createdAt: 1750000000000 }));
  assert.equal(store.getNote('a').createdAt, 1750000000000);
  store.applyNote(note('b', '旧笔记', { createdAt: null }));
  assert.equal(store.getNote('b').createdAt, null, '旧数据创建时间未知时保持 null，不拿 mtime 冒充');
});

test('置顶按 noteId 各自 LWW：时间新的赢，同一毫秒置顶优先于取消置顶', () => {
  const { store } = freshStore();
  let r = store.applyPin({ noteId: 'a', pinned: true, updatedAt: 1000 });
  assert.equal(r.status, 'applied');
  assert.equal(r.pinned, true);
  // 更早的「取消置顶」不覆盖
  r = store.applyPin({ noteId: 'a', pinned: false, updatedAt: 900 });
  assert.equal(r.pinned, true, '更早的取消置顶被忽略');
  assert.equal(r.seq, 1, '没有产生新 seq');
  // 更晚的取消置顶生效
  r = store.applyPin({ noteId: 'a', pinned: false, updatedAt: 1100 });
  assert.equal(r.pinned, false);
  assert.equal(r.seq, 2);
  // 同一毫秒：置顶赢
  store.applyPin({ noteId: 'b', pinned: false, updatedAt: 2000 });
  r = store.applyPin({ noteId: 'b', pinned: true, updatedAt: 2000 });
  assert.equal(r.pinned, true);
  // 不同 noteId 互不影响
  assert.equal(store.applyPin({ noteId: 'a', pinned: true, updatedAt: 3000 }).pinned, true);
  // 变更流不是事件日志：每个 noteId 只留最新一行（原地换 seq）。a 最终置顶(seq 5)、b 最终置顶(seq 4)
  const pins = drain(store, 0).pins;
  assert.deepEqual(pins.map((p) => [p.noteId, p.pinned, p.seq]), [['b', true, 4], ['a', true, 5]]);
});

test('变更流每个条目只留最新状态：停在旧游标的设备也能一次拿到最终状态', () => {
  const { store } = freshStore();
  store.applyNote(note('a', 'v1'));
  store.applyNote(note('a', 'v2', { baseRev: 1 }));
  store.applyPin({ noteId: 'a', pinned: true, updatedAt: 3 });
  store.applyPin({ noteId: 'a', pinned: false, updatedAt: 4 });
  // 设备 X 只见过 seq 1（a 的 v1）：从 1 追必须拿到 a 的 v2 和最终「未置顶」
  const x = drain(store, 1);
  assert.deepEqual(x.notes.map((n) => [n.noteId, n.rev, n.content]), [['a', 2, 'v2']]);
  assert.deepEqual(x.pins.map((p) => [p.noteId, p.pinned]), [['a', false]]);
});

test('追页过程中条目被改：新 seq 在下一次调用的上界之内，当页就能拿到，不会漏', () => {
  const { store } = freshStore();
  for (let i = 0; i < 5; i++) store.applyNote(note(`n${i}`, `v${i}`));
  // 第一页（limit 3）拿到 seq 1..3
  const p1 = store.changesSince(0, 3);
  assert.equal(p1.cursor, 3);
  assert.equal(p1.hasMore, true);
  // 就在这时 n4（seq 5）被改了：它的行换到 seq 6
  store.applyNote(note('n4', 'v4-new', { baseRev: 1 }));
  // 客户端拿 p1.cursor 继续追：上界是这次调用时读的（6），n4 的新版直接在这一页里
  const p2 = store.changesSince(p1.cursor, 3);
  assert.deepEqual(p2.notes.map((n) => [n.noteId, n.content]), [['n3', 'v3'], ['n4', 'v4-new']]);
  assert.equal(p2.hasMore, false);
  assert.equal(p2.cursor, 6, '游标是实际看到的最后一个 seq');
  // 游标语义是「> since 的当前行」：同一轮里没有新变更时什么都不用拿
  assert.deepEqual(drain(store, p2.cursor).notes, []);
});

test('置顶重推是幂等的，不产生新 seq', () => {
  const { store } = freshStore();
  store.applyPin({ noteId: 'a', pinned: true, updatedAt: 1000 });
  const seq = store.health().cursor;
  store.applyPin({ noteId: 'a', pinned: true, updatedAt: 1000 });
  assert.equal(store.health().cursor, seq);
});

test('notes 和 pins 共用一条 seq 序列，变更流按 seq 交错返回、分页正确', () => {
  const { store } = freshStore();
  store.applyNote(note('a', 'a'));
  store.applyPin({ noteId: 'a', pinned: true, updatedAt: 1 });
  store.applyNote(note('b', 'b'));
  store.applyPin({ noteId: 'b', pinned: true, updatedAt: 2 });
  const p1 = store.changesSince(0, 2);
  assert.equal(p1.hasMore, true);
  assert.equal(p1.cursor, 2);
  assert.equal(p1.notes.length + p1.pins.length, 2);
  const p2 = store.changesSince(p1.cursor, 2);
  assert.equal(p2.hasMore, false, '第二页正好到顶');
  assert.equal(p2.cursor, 4);
  const p3 = store.changesSince(p2.cursor, 2);
  assert.equal(p3.hasMore, false);
  assert.equal(p3.cursor, 4);
  // 拼起来顺序和 seq 一致
  const kinds = [...p1.notes.map(() => 'n'), ...p1.pins.map(() => 'p'), ...p2.notes.map(() => 'n'), ...p2.pins.map(() => 'p')];
  assert.deepEqual(kinds, ['n', 'p', 'n', 'p']);
});

test('非法条目逐条返回 error，不影响同批其它条目，也不写入', () => {
  const { store } = freshStore();
  const bad = [
    null, 'x', {},
    { noteId: 'ok/slash', baseRev: 0, content: 'a', updatedAt: 1 },
    { noteId: '..', baseRev: 0, content: 'a', updatedAt: 1 },
    { noteId: 'x'.repeat(129), baseRev: 0, content: 'a', updatedAt: 1 },
    { noteId: 'a', baseRev: -1, content: 'a', updatedAt: 1 },
    { noteId: 'a', baseRev: 1.5, content: 'a', updatedAt: 1 },
    { noteId: 'a', baseRev: 0, updatedAt: 1 },
    { noteId: 'a', baseRev: 0, content: 'a', updatedAt: -1 },
    { noteId: 'a', baseRev: 0, content: 'a', updatedAt: 'now' },
    { noteId: 'a', baseRev: 0, content: 'a', updatedAt: 1, createdAt: -5 },
    { noteId: 'a', baseRev: 0, content: 'x'.repeat(MAX_CONTENT_BYTES + 1), updatedAt: 1 },
  ];
  for (const entry of bad) {
    const r = store.applyNote(entry);
    assert.equal(r.status, 'error', `应当拒绝：${JSON.stringify(entry).slice(0, 60)}`);
    assert.ok(typeof r.message === 'string' && r.message.length > 0);
  }
  assert.equal(store.getNote('a'), null);
  assert.equal(store.health().cursor, 0, '非法条目不消耗 seq');
  // 合法的 128 字符、正好到达上限的正文
  assert.equal(store.applyNote({ noteId: 'x'.repeat(128), baseRev: 0, content: 'a', updatedAt: 1 }).status, 'applied');
  assert.equal(store.applyNote(note('big', 'x'.repeat(MAX_CONTENT_BYTES))).status, 'applied');
  for (const p of [null, {}, { noteId: 'a', pinned: 'yes', updatedAt: 1 }, { noteId: 'a', pinned: true, updatedAt: -1 }, { noteId: 'a/b', pinned: true, updatedAt: 1 }]) {
    assert.equal(store.applyPin(p).status, 'error');
  }
});

test('isValidNoteId 与两端 Vault v1 同一条规则', () => {
  for (const ok of ['a', '旧笔记的文件名 stem', '01ARZ3NDEKTSV4RRFFQ69G5FAV', 'x'.repeat(128), 'a.b', 'a b']) assert.equal(isValidNoteId(ok), true, ok);
  for (const bad of ['', '.', '..', 'a/b', 'a\\b', 'a\0b', 'x'.repeat(129), null, undefined, 42]) assert.equal(isValidNoteId(bad), false, String(bad));
  // 按 Unicode 码点数，不按 UTF-16 长度
  assert.equal(isValidNoteId('📝'.repeat(128)), true);
  assert.equal(isValidNoteId('📝'.repeat(129)), false);
});

test('changesSince 拒绝非法 since；事务回滚后不留半截数据', () => {
  const { store } = freshStore();
  assert.throws(() => store.changesSince(-1), SyncError);
  assert.throws(() => store.changesSince(1.5), SyncError);
  assert.throws(() => store.changesSince('0'), SyncError);
  assert.throws(() => store.transaction(() => {
    store.applyNote(note('a', 'a'));
    throw new Error('中途失败');
  }), /中途失败/);
  assert.equal(store.getNote('a'), null);
  assert.equal(store.health().cursor, 0, '回滚后 seq 计数器也还原');
  assert.equal(store.applyNote(note('b', 'b')).seq, 1);
});

test('exportAll 给出完整数据，重新打开数据库后数据都在', () => {
  const { store, file } = freshStore();
  store.applyNote(note('a', '内容'));
  store.applyPin({ noteId: 'a', pinned: true, updatedAt: 1 });
  const dump = store.exportAll();
  assert.equal(dump.protocolVersion, 1);
  assert.equal(dump.notes.length, 1);
  assert.equal(dump.pins.length, 1);
  assert.equal(dump.revisions.length, 0);
  assert.equal(dump.seq, 2);
  const reopened = Store.open(file);
  assert.equal(reopened.getNote('a').content, '内容');
  assert.deepEqual(reopened.health(), { ok: true, protocolVersion: 1, cursor: 2, noteCount: 1 });
});

test('历史归档：更新和删除前自动把旧版写入 note_revisions；新建、幂等重试、冲突不产生脏记录', () => {
  let clock = 1000;
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'shanji-rev-'));
  const store = Store.open(path.join(dir, 'test.db'), { now: () => ++clock });
  store.applyNote(note('a', 'v1', { updatedAt: 100 }));
  assert.deepEqual(store.listRevisions('a'), [], '新建时不重复归档');

  // 幂等重试与冲突均不归档
  store.applyNote(note('a', 'v1', { baseRev: 0, updatedAt: 100 }));
  store.applyNote(note('a', '冲突内容', { baseRev: 0, updatedAt: 105 }));
  assert.deepEqual(store.listRevisions('a'), []);

  // 更新 v1 -> v2 -> v3，再删除
  store.applyNote(note('a', 'v2', { baseRev: 1, updatedAt: 200 }));
  store.applyNote(note('a', 'v3', { baseRev: 2, updatedAt: 300 }));
  store.applyNote(note('a', '', { baseRev: 3, deleted: true, updatedAt: 400 }));

  const revs = store.listRevisions('a');
  assert.deepEqual(revs.map((r) => [r.rev, r.content, r.deleted]), [
    [3, 'v3', false],
    [2, 'v2', false],
    [1, 'v1', false],
  ]);
  assert.equal(store.getRevision('a', 4).current, true);
  assert.equal(store.getRevision('a', 4).deleted, true);
  assert.equal(store.getRevision('a', 2).current, false);
  assert.equal(store.getRevision('a', 2).content, 'v2');
  assert.equal(store.getRevision('a', 99), null);
});

test('回退 restoreRevision：向前发布新 rev/seq，同步流可见，已删笔记可复活，回退本身也可再撤销', () => {
  let clock = 5000;
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'shanji-restore-'));
  const store = Store.open(path.join(dir, 'test.db'), { now: () => (clock += 10) });

  store.applyNote(note('a', '最初好内容', { createdAt: 100, updatedAt: 101 }));
  store.applyNote(note('a', '误改内容', { baseRev: 1, updatedAt: 201 }));
  store.applyNote(note('a', '', { baseRev: 2, deleted: true, updatedAt: 301 }));
  const seqBeforeRestore = store.health().cursor;
  assert.equal(store.health().noteCount, 0);

  // 从已删除（rev 3）回退到 rev 1
  const res = store.restoreRevision('a', 1);
  assert.equal(res.changed, true);
  assert.equal(res.fromRev, 3);
  assert.equal(res.targetRev, 1);
  assert.equal(res.note.rev, 4, 'rev 向前递增，不倒退');
  assert.equal(res.note.seq, seqBeforeRestore + 1, 'seq 向前递增');
  assert.equal(res.note.deleted, false, '已删笔记已复活');
  assert.equal(res.note.content, '最初好内容');
  assert.equal(res.note.createdAt, 100, '保留原创建时间');
  assert.equal(store.health().noteCount, 1);

  // 客户端拿旧游标拉 changes 就能收到回退后的版本
  const pulled = drain(store, seqBeforeRestore);
  assert.deepEqual(pulled.notes.map((n) => [n.noteId, n.rev, n.deleted, n.content]), [['a', 4, false, '最初好内容']]);

  // 重复回退到相同内容是无操作（不涨 rev/seq）
  const noop = store.restoreRevision('a', 1);
  assert.equal(noop.changed, false);
  assert.equal(store.getNote('a').rev, 4);

  // 回退前的墓碑（rev 3）也被归档了，所以连回退本身都可以再撤销
  const undo = store.restoreRevision('a', 3);
  assert.equal(undo.changed, true);
  assert.equal(undo.note.rev, 5);
  assert.equal(undo.note.deleted, true);

  // 不存在的 noteId / rev 报 404
  assert.throws(() => store.restoreRevision('missing', 1), (e) => e instanceof SyncError && e.status === 404);
  assert.throws(() => store.restoreRevision('a', 99), (e) => e instanceof SyncError && e.status === 404);
});

test('历史裁剪：按 maxRevisions 仅保留每篇最新的 N 版，且不同笔记互不影响；事务回滚一并撤销归档', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'shanji-prune-'));
  const store = Store.open(path.join(dir, 'test.db'), { maxRevisions: 3 });

  store.applyNote(note('a', 'v1'));
  for (let r = 2; r <= 6; r++) store.applyNote(note('a', `v${r}`, { baseRev: r - 1 }));
  store.applyNote(note('b', 'b1'));
  store.applyNote(note('b', 'b2', { baseRev: 1 }));

  // a 一共归档了 v1..v5，按上限 3 只留最新的 v5, v4, v3
  assert.deepEqual(store.listRevisions('a').map((r) => r.rev), [5, 4, 3]);
  assert.deepEqual(store.listRevisions('b').map((r) => r.rev), [1]);

  // 事务中途失败：归档和更新一起回滚
  assert.throws(() => store.transaction(() => {
    store.applyNote(note('b', 'b3-abort', { baseRev: 2 }));
    throw new Error('boom');
  }), /boom/);
  assert.equal(store.getNote('b').rev, 2);
  assert.deepEqual(store.listRevisions('b').map((r) => r.rev), [1]);

  // maxRevisions=0 不裁剪
  const unlimited = Store.open(path.join(dir, 'unlimited.db'), { maxRevisions: 0 });
  unlimited.applyNote(note('u', 'v1'));
  for (let r = 2; r <= 8; r++) unlimited.applyNote(note('u', `v${r}`, { baseRev: r - 1 }));
  assert.equal(unlimited.listRevisions('u').length, 7);
});
