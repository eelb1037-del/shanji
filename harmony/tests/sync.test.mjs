import test from 'node:test';
import assert from 'node:assert/strict';
import {
  contentHash, fileNameFor, conflictContent, CONFLICT_SUFFIX, initialState, parseState, serializeState,
  computePlan, makeClient, SyncError, sha256,
} from '../entry/src/main/resources/rawfile/www/sync.mjs';
import { createHash } from 'node:crypto';

// 这组用例和 macOS 端 SyncEngineTests.swift 的 syncPlannerTests 是同一张状态矩阵：
// 两端对「什么算冲突」的判定必须一致，否则同一篇会在两端各生成一份冲突副本
const now = 1760000100000;
const h = contentHash;
const state = (notes, pins = {}) => ({ schemaVersion: 1, deviceId: 'dev-test', cursor: 0, notes, pins });
const ns = (rev, hash, deleted = false, updatedAt = 1) => ({ rev, sha256: hash, deleted, updatedAt });
const snap = (contents, { files = {}, pins = {}, unsaved = [] } = {}) => ({ files, hashes: Object.fromEntries(Object.entries(contents).map(([k, v]) => [k, h(v)])), pins, unsavedDraftIds: new Set(unsaved) });
const remote = (id, rev, content, { deleted = false, updatedAt = 1 } = {}) => ({ noteId: id, rev, seq: rev, content, createdAt: null, updatedAt, deleted, deletedAt: deleted ? updatedAt : null });
const rpin = (id, pinned, updatedAt) => ({ noteId: id, pinned, updatedAt, seq: 0 });
const plan = (snapshot, remoteNotes = [], remotePins = [], st = state({})) => computePlan({ snapshot, remoteNotes, remotePins, state: st, cursor: 7, now });

test('sha256 与 node:crypto 一致（含长文本、多字节）', () => {
  for (const t of ['', 'abc', 'x'.repeat(55), 'x'.repeat(56), 'x'.repeat(64), 'x'.repeat(65), '闪记 · 中文 ✓', 'y'.repeat(200000)]) {
    assert.equal(sha256(t), createHash('sha256').update(t, 'utf8').digest('hex'), `len ${t.length}`);
  }
  assert.equal(contentHash('a\r\nb\rc'), h('a\nb\nc'), 'CRLF / CR / LF 归一后哈希一致');
});

test('文件名与冲突副本：和 macOS 端逐字一致', () => {
  assert.equal(fileNameFor('会议纪要\n正文', '未命名'), '会议纪要');
  assert.equal(fileNameFor('a/b:c*d?e', '未命名'), 'a-b-c-d-e');
  assert.equal(fileNameFor('#标签 另一端改的', '未命名'), '-标签 另一端改的');
  assert.equal(fileNameFor('', '未命名'), '未命名');
  assert.equal(conflictContent('标题\n正文'), '标题（冲突副本）\n正文');
});

test('本地新建 / 改过，远端没提：推', () => {
  assert.deepEqual(plan(snap({ a: '新笔记' })).actions.a, { type: 'pushLocal' });
  const p = plan(snap({ a: '新' }), [], [], state({ a: ns(2, h('旧')) }));
  assert.deepEqual(p.actions.a, { type: 'pushLocal' });
  assert.equal(p.notes.a.rev, 2, '推送前 rev 保持');
  const q = plan(snap({ a: '一样' }), [], [], state({ a: ns(2, h('一样')) }));
  assert.equal(q.actions.a, undefined);
  assert.equal(q.summary, '已是最新');
});

test('本地删了，远端没提：推删除；两边都是墓碑则不动', () => {
  const st = state({ a: ns(3, h('x')) });
  const p = plan(snap({}), [], [], st);
  assert.deepEqual(p.actions.a, { type: 'pushDelete' });
  // 状态此刻不能变成墓碑：要等推送 applied 之后执行层再记。提前记的话，推送一失败
  // 下一轮就以为已经删成功，这次删除永远推不上去
  assert.deepEqual(p.notes.a, ns(3, h('x')), '推送前状态保持原样（墓碑等 applied 之后才记）');
  const q = plan(snap({}), [], [], state({ a: ns(3, '', true) }));
  assert.equal(q.actions.a, undefined);
});

test('远端正文：本地没有 → 拉下来；本地没改 → 接受并沿用文件名；相同内容 → 只快进 rev', () => {
  const p = plan(snap({}), [remote('a', 1, '来自服务端')]);
  assert.deepEqual(p.actions.a, { type: 'writeRemote', content: '来自服务端', preferFile: null, createdAt: null });
  assert.equal(p.notes.a.rev, 1);
  const q = plan(snap({ a: '旧' }, { files: { a: 'a.txt' } }), [remote('a', 2, '新')], [], state({ a: ns(1, h('旧')) }));
  assert.deepEqual(q.actions.a, { type: 'writeRemote', content: '新', preferFile: 'a.txt', createdAt: null });
  const r = plan(snap({ a: '相同' }), [remote('a', 2, '相同')], [], state({ a: ns(1, h('旧')) }));
  assert.equal(r.actions.a, undefined);
  assert.equal(r.notes.a.rev, 2);
});

test('幂等重试 / 服务端墓碑后本地恢复', () => {
  const p = plan(snap({ a: '我推的' }), [remote('a', 2, '我推的')], [], state({ a: ns(1, h('旧')) }));
  assert.equal(p.actions.a, undefined, '重推同样的内容不冲突');
  const q = plan(snap({ a: '我推的' }), [remote('a', 2, '我推的')], [], state({ a: ns(2, h('我推的')) }));
  assert.equal(q.actions.a, undefined, 'rev 和内容都已对齐');
  const r = plan(snap({ a: '恢复的内容' }), [], [], state({ a: ns(2, '', true) }));
  assert.deepEqual(r.actions.a, { type: 'pushLocal' }, '本地有内容、服务端是墓碑 → 推上去恢复');
});

test('冲突：两边都改且不同 → 另存 + 接远端；远端删、本地改 → 另存 + 删', () => {
  const p = plan(snap({ a: '我改的' }, { files: { a: 'a.txt' } }), [remote('a', 2, '他改的')], [], state({ a: ns(1, h('旧')) }));
  assert.deepEqual(p.actions.a, { type: 'conflictThenWriteRemote', content: '他改的', preferFile: 'a.txt', createdAt: null });
  assert.deepEqual(p.conflictIds, ['a']);
  assert.equal(p.notes.a.rev, 2);
  assert.match(p.summary, /1 篇冲突已另存/);
  const q = plan(snap({ a: '我改的' }), [remote('a', 2, '', { deleted: true })], [], state({ a: ns(1, h('旧')) }));
  assert.deepEqual(q.actions.a, { type: 'conflictThenTrash' });
  assert.deepEqual(q.conflictIds, ['a']);
  assert.deepEqual(q.trashIds, ['a']);
});

test('连改两次：本机上一轮推的回声不算远端改动，不产生冲突副本', () => {
  // 推送后 cursor 不前移，下一轮 changes 会把本机刚推的那条原样拉回来。
  // 以前它被当成「远端也改了」，第二次编辑就被另存成冲突副本、本体回退到第一次的内容
  const st = state({ a: ns(3, h('第一次改')) });
  const p = plan(snap({ a: '第二次改' }), [remote('a', 3, '第一次改')], [], st);
  assert.deepEqual(p.actions.a, { type: 'pushLocal' }, '自己的回声（rev 3 = 已确认的 rev 3）→ 照样推本地的新内容');
  assert.deepEqual(p.conflictIds, [], '不产生冲突副本');
  assert.equal(p.notes.a.rev, 3, '推送前 rev 保持 3');
  const q = plan(snap({ a: '第一次改' }), [remote('a', 3, '第一次改')], [], st);
  assert.equal(q.actions.a, undefined, '本地没改 + 回声 → 什么都不做');
  const r = plan(snap({ a: '第二次改' }), [remote('a', 4, '别人的')], [], st);
  assert.equal(r.actions.a.type, 'conflictThenWriteRemote', '远端 rev 确实更新了才是真的冲突');
  const s = plan(snap({}), [remote('a', 3, '第一次改')], [], st);
  assert.deepEqual(s.actions.a, { type: 'pushDelete' }, '本地删了 + 回声 → 推墓碑（原来靠专门的一格，现在由同一条规则覆盖）');
});

test('本地删了、远端正文未改 → 推墓碑（不复活）；远端又改了 → 拉回来', () => {
  const st = state({ a: ns(1, h('旧')) });
  const p = plan(snap({}), [remote('a', 1, '旧')], [], st);
  assert.deepEqual(p.actions.a, { type: 'pushDelete' }, '远端 rev 没变：本地删除赢');
  const q = plan(snap({}), [remote('a', 2, '别人又改的')], [], st);
  assert.equal(q.actions.a.type, 'writeRemote', '远端在我删之后又改了：以远端为准');
});

test('远端删除：本地没改 → 进废纸篓；本地本来就没有 → 只记墓碑', () => {
  const p = plan(snap({ a: '旧' }), [remote('a', 2, '', { deleted: true })], [], state({ a: ns(1, h('旧')) }));
  assert.deepEqual(p.actions.a, { type: 'trashLocal' });
  assert.equal(p.notes.a.deleted, true);
  const q = plan(snap({}), [remote('a', 2, '', { deleted: true })]);
  assert.equal(q.actions.a, undefined);
  assert.equal(q.notes.a.deleted, true);
});

test('置顶 LWW：本地改动的时间一律取 now；推送前不改置顶状态', () => {
  // scan() 给首次置顶的本地时间是 0（.pins.json 不记时间）。以前直接拿它推，新置顶带着 1970 年的时间戳，
  // 永远输给远端任何带真实时间的取消置顶
  const p = plan(snap({ a: 'x' }, { pins: { a: 0 } }));
  assert.deepEqual(p.pushPins, [{ noteId: 'a', pinned: true, updatedAt: now }], '新置顶 → 推，时间用 now');
  assert.equal(p.pins.a, undefined, '推送前不改置顶状态（等 applied）');
  const q = plan(snap({ a: 'x' }), [], [rpin('a', true, 900)]);
  assert.deepEqual(q.applyPins, { a: true });
  assert.deepEqual(q.pushPins, []);
  const r = plan(snap({ a: 'x' }, { pins: {} }), [], [rpin('a', true, 700)], state({ a: ns(1, h('x')) }, { a: { pinned: true, updatedAt: 500 } }));
  assert.deepEqual(r.pushPins, [{ noteId: 'a', pinned: false, updatedAt: now }], '本地取消置顶 → 推「未置顶」');
  assert.deepEqual(r.pins.a, { pinned: true, updatedAt: 500 }, '推送前不改置顶状态、也不回写本地');
  assert.deepEqual(r.applyPins, {});
  const s = plan(snap({ a: 'x' }, { pins: { a: 500 } }), [], [rpin('a', false, 999)], state({ a: ns(1, h('x')) }, { a: { pinned: true, updatedAt: 500 } }));
  assert.deepEqual(s.applyPins, { a: false }, '远端取消且更新 → 接受');
  const t = plan(snap({ a: 'x' }, { pins: { a: 500 } }), [], [rpin('a', true, 999)], state({ a: ns(1, h('x')) }, { a: { pinned: true, updatedAt: 500 } }));
  assert.deepEqual(t.applyPins, {}); assert.deepEqual(t.pushPins, []); assert.deepEqual(t.pins.a, { pinned: true, updatedAt: 999 }, '两边都置顶 → 只对齐时间');
});

test('状态文件：往返一致，坏文件报错；老文件没有 maxSeqSeen 时拿 cursor 兜底', () => {
  const st = { ...initialState('d1'), cursor: 42, maxSeqSeen: 57, notes: { a: ns(1, h('x')) } };
  assert.deepEqual(parseState(serializeState(st), 'd1'), st);
  assert.throws(() => parseState('{bad', 'd1'), SyncError);
  assert.throws(() => parseState(JSON.stringify({ schemaVersion: 2 }), 'd1'), SyncError);
  assert.equal(parseState('', 'd1').deviceId, 'd1');
  const old = parseState(JSON.stringify({ schemaVersion: 1, deviceId: 'd1', cursor: 42, notes: {}, pins: {} }), 'd1');
  assert.equal(old.maxSeqSeen, 42, '老状态文件：maxSeqSeen = cursor');
});

test('客户端：401 / 5xx / 4xx 的分类，changes 翻页', async () => {
  const calls = [];
  const http = async (method, url, headers, body) => {
    calls.push({ method, url, hasAuth: headers.Authorization, body });
    if (url.endsWith('/health')) return { status: 401, text: '{"ok":false}' };
    if (url.includes('since=0')) return { status: 200, text: JSON.stringify({ ok: true, cursor: 5, hasMore: true, notes: [remote('a', 1, 'x')], pins: [] }) };
    if (url.includes('since=5')) return { status: 200, text: JSON.stringify({ ok: true, cursor: 9, hasMore: false, notes: [remote('b', 1, 'y')], pins: [] }) };
    return { status: 500, text: '' };
  };
  const c = makeClient(http, { baseUrl: 'https://sync.example/', token: 'a'.repeat(64) });
  await assert.rejects(c.health(), (e) => e.code === 'unauthorized');
  const r = await c.changes(0);
  assert.equal(r.cursor, 9);
  assert.deepEqual(r.notes.map((n) => n.noteId), ['a', 'b'], '两页合并');
  assert.equal(r.upper, null, '老服务端不回 upper：是 null，不是 undefined');
  assert.ok(calls.every((x) => x.hasAuth === `Bearer ${'a'.repeat(64)}`));
  assert.equal(calls[1].url, 'https://sync.example/api/v1/changes?since=0', 'base 末尾斜杠去掉了');
  await assert.rejects(c.push({ notes: [] }), (e) => e.code === 'server');
  // 新服务端在响应里带 upper（此刻的最大 seq）：多页时取最后一页的
  const c3 = makeClient(async (m, u) => ({ status: 200, text: JSON.stringify(u.includes('since=0')
    ? { ok: true, cursor: 5, hasMore: true, upper: 9, notes: [], pins: [] }
    : { ok: true, cursor: 9, hasMore: false, upper: 9, notes: [], pins: [] }) }), { baseUrl: 'https://sync.example', token: 't' });
  assert.equal((await c3.changes(0)).upper, 9, 'changes 回服务端此刻的最大 seq');
  const urls = [];
  const c2 = makeClient(async (m, u) => { urls.push(u); return { status: 200, text: JSON.stringify({ ok: true, cursor: 1, hasMore: false, notes: [], pins: [] }) }; },
    { baseUrl: 'https://sync.example', token: 't', pageSize: 20 });
  await c2.changes(0);
  assert.equal(urls[0], 'https://sync.example/api/v1/changes?since=0&limit=20', 'pageSize：每页少拉几条（鸿蒙端的响应要经原生桥回传）');
});
