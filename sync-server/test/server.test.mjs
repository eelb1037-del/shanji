import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createInsecureServerForTests, timingSafeEqualHex, MAX_BODY_BYTES } from '../server.mjs';
import { Store } from '../store.mjs';

const TOKEN = 'a'.repeat(64);
const AUTH = { authorization: `Bearer ${TOKEN}` };

// 起一个测试服务，返回 base 地址和收尾函数。每个测试用自己的 store 和限流表
async function start({ token = TOKEN, now, trustProxy = false } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'shanji-sync-http-'));
  const store = Store.open(path.join(dir, 't.db'));
  const { server } = createInsecureServerForTests({ store, token, now, log: () => {}, trustProxy });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const base = `http://127.0.0.1:${server.address().port}`;
  const call = async (method, p, { body, headers = {}, raw } = {}) => {
    const res = await fetch(base + p, {
      method,
      headers: { ...(body !== undefined || raw !== undefined ? { 'content-type': 'application/json' } : {}), ...headers },
      body: raw !== undefined ? raw : body !== undefined ? JSON.stringify(body) : undefined,
    });
    const text = await res.text();
    let json = null;
    try { json = JSON.parse(text); } catch { /* 非 JSON */ }
    return { status: res.status, json, text, headers: res.headers };
  };
  const close = () => new Promise((r) => { server.closeAllConnections?.(); server.close(r); });
  return { store, call, close, base };
}

test('没带 Token、格式不对、错误的 Token 都 401，包括 health', async (t) => {
  const s = await start(); t.after(s.close);
  for (const headers of [{}, { authorization: 'Bearer ' }, { authorization: 'Basic abc' }, { authorization: `Bearer ${'a'.repeat(63)}` },
    { authorization: `Bearer ${'A'.repeat(64)}` }, { authorization: `Bearer ${'b'.repeat(64)}` }, { authorization: `Bearer ${'g'.repeat(64)}` }]) {
    const r = await s.call('GET', '/api/v1/health', { headers });
    assert.equal(r.status, 401, JSON.stringify(headers));
    assert.equal(r.json.ok, false);
  }
  const ok = await s.call('GET', '/api/v1/health', { headers: AUTH });
  assert.equal(ok.status, 200);
  assert.deepEqual(ok.json, { ok: true, protocolVersion: 1, cursor: 0, noteCount: 0 });
});

test('timingSafeEqualHex：相同/不同/长度不同', () => {
  assert.equal(timingSafeEqualHex(TOKEN, TOKEN), true);
  assert.equal(timingSafeEqualHex(TOKEN, 'b'.repeat(64)), false);
  assert.equal(timingSafeEqualHex(TOKEN, 'a'.repeat(63)), false);
  assert.equal(timingSafeEqualHex(TOKEN, ''), false);
});

test('鉴权失败按 IP 限流：每分钟 10 次之后，正确的 Token 也暂时进不来，窗口过后恢复', async (t) => {
  let clock = 1_000_000;
  const s = await start({ now: () => clock }); t.after(s.close);
  for (let i = 0; i < 10; i++) assert.equal((await s.call('GET', '/api/v1/health', { headers: { authorization: 'Bearer ' + 'b'.repeat(64) } })).status, 401);
  const limited = await s.call('GET', '/api/v1/health', { headers: AUTH });
  assert.equal(limited.status, 401, '被限流的 IP 即使带上正确 Token 也拒绝');
  clock += 60_001;
  const recovered = await s.call('GET', '/api/v1/health', { headers: AUTH });
  assert.equal(recovered.status, 200, '窗口过后恢复');
});

test('成功的请求不计入限流', async (t) => {
  const s = await start(); t.after(s.close);
  for (let i = 0; i < 30; i++) assert.equal((await s.call('GET', '/api/v1/health', { headers: AUTH })).status, 200);
});

test('经过反代（trustProxy）：限流按 X-Forwarded-For 的客户端 IP 各算各的，一个来源被封不影响别的', async (t) => {
  const s = await start({ trustProxy: true }); t.after(s.close);
  const wrong = { authorization: 'Bearer ' + 'b'.repeat(64) };
  // 攻击者 1.2.3.4 失败 10 次
  for (let i = 0; i < 10; i++) {
    await s.call('GET', '/api/v1/health', { headers: { ...wrong, 'x-forwarded-for': '1.2.3.4' } });
  }
  assert.equal((await s.call('GET', '/api/v1/health', { headers: { ...wrong, 'x-forwarded-for': '1.2.3.4' } })).status, 401);
  // 你自己（5.6.7.8）带着正确 Token 照常进来
  const mine = await s.call('GET', '/api/v1/health', { headers: { ...AUTH, 'x-forwarded-for': '5.6.7.8' } });
  assert.equal(mine.status, 200);
  // 多个项时按末尾一项算（第一项可能是客户端伪造的）：被限的是 10.0.0.1
  for (let i = 0; i < 10; i++) await s.call('GET', '/api/v1/health', { headers: { ...wrong, 'x-forwarded-for': '9.9.9.9, 10.0.0.1' } });
  assert.equal((await s.call('GET', '/api/v1/health', { headers: { ...AUTH, 'x-forwarded-for': '9.9.9.9, 10.0.0.1' } })).status, 401, '被限的是末尾的 10.0.0.1');
  assert.equal((await s.call('GET', '/api/v1/health', { headers: { ...AUTH, 'x-forwarded-for': '10.0.0.1, 9.9.9.9' } })).status, 200, '换成末尾是别的来源就不受影响');
});

test('伪造 X-Forwarded-For 绕不过限流：Caddy 把真实来源追加在末尾，限流按末尾一项算', async (t) => {
  const s = await start({ trustProxy: true }); t.after(s.close);
  const wrong = { authorization: 'Bearer ' + 'b'.repeat(64) };
  // 攻击者每次带一个不同的假 XFF，真实来源 203.0.113.9 被 Caddy 追加在末尾
  let limited = 0;
  for (let i = 0; i < 40; i++) {
    const r = await s.call('GET', '/api/v1/health', { headers: { ...wrong, 'x-forwarded-for': `1.2.3.${i}, 203.0.113.9` } });
    // 被限流的 IP 即使带错 Token 也还是 401，所以要换个办法看：用正确的 Token 试同一个来源
  }
  // 真实来源已被封：带正确 Token 也进不来
  const mine = await s.call('GET', '/api/v1/health', { headers: { ...AUTH, 'x-forwarded-for': `9.9.9.9, 203.0.113.9` } });
  assert.equal(mine.status, 401, '伪造前面的项不能让真实来源逃脱限流');
  // 另一个真实来源不受影响
  const other = await s.call('GET', '/api/v1/health', { headers: { ...AUTH, 'x-forwarded-for': `203.0.113.9, 198.51.100.7` } });
  assert.equal(other.status, 200);
});

test('限流表超过 1000 条时清掉过期条目（公网多 IP 扫描不会让内存无限涨）', async (t) => {
  let clock = 1_000_000;
  const failures = new Map();
  const { Store } = await import('../store.mjs');
  const { createInsecureServerForTests } = await import('../server.mjs');
  const store = Store.open(':memory:');
  const { server } = createInsecureServerForTests({ store, token: TOKEN, now: () => clock, log: () => {}, trustProxy: true, authFailures: failures });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  t.after(() => new Promise((r) => { server.closeAllConnections?.(); server.close(r); }));
  const base = `http://127.0.0.1:${server.address().port}`;
  const wrong = { authorization: 'Bearer ' + 'b'.repeat(64) };
  // 1001 个不同来源各失败一次，都还没过期
  for (let i = 0; i < 1001; i++) {
    await fetch(`${base}/api/v1/health`, { headers: { ...wrong, 'x-forwarded-for': `10.${Math.floor(i / 256)}.${i % 256}.1` } });
  }
  assert.ok(failures.size <= 1000, `表大小 ${failures.size}，应被压到 1000 以内`);
  // 过期的会被清：时间前进后新失败触发清理
  clock += 120_000;
  await fetch(`${base}/api/v1/health`, { headers: { ...wrong, 'x-forwarded-for': '172.16.0.1' } });
  assert.ok(failures.size <= 2, `过期清理后表大小 ${failures.size}`);
});

test('changes 的 limit 参数：透传给 store，非法值 400', async (t) => {
  const s = await start(); t.after(s.close);
  const note = (id) => ({ noteId: id, baseRev: 0, content: 'x', updatedAt: 1 });
  await s.call('POST', '/api/v1/push', { headers: AUTH, body: { notes: [note('a'), note('b'), note('c')] } });
  const one = await s.call('GET', '/api/v1/changes?since=0&limit=1', { headers: AUTH });
  assert.equal(one.json.notes.length, 1);
  assert.equal(one.json.hasMore, true);
  assert.equal(one.json.cursor, 1);
  const big = await s.call('GET', '/api/v1/changes?since=0&limit=99999', { headers: AUTH });
  assert.equal(big.json.notes.length, 3, '超过上限被夹到 500');
  for (const bad of ['-1', 'abc', '1.5']) {
    assert.equal((await s.call(`GET`, `/api/v1/changes?since=0&limit=${bad}`, { headers: AUTH })).status, 400, `limit=${bad}`);
  }
});

test('没开 trustProxy 时忽略 X-Forwarded-For：伪造这个头绕不过限流', async (t) => {
  const s = await start({ trustProxy: false }); t.after(s.close);
  const wrong = { authorization: 'Bearer ' + 'b'.repeat(64) };
  for (let i = 0; i < 10; i++) await s.call('GET', '/api/v1/health', { headers: { ...wrong, 'x-forwarded-for': `10.${i}.0.1` } });
  // 换个伪造的 XFF 继续：仍按真实 socket 地址计数，已经满了
  assert.equal((await s.call('GET', '/api/v1/health', { headers: { ...wrong, 'x-forwarded-for': '99.99.99.99' } })).status, 401);
  assert.equal((await s.call('GET', '/api/v1/health', { headers: { ...AUTH, 'x-forwarded-for': '98.98.98.98' } })).status, 401, '正确的 Token 也被限了（同一个真实 IP）');
});

test('changes：since 缺省为 0；非法值 400；响应结构和分页字段', async (t) => {
  const s = await start(); t.after(s.close);
  const note = (id, c, extra = {}) => ({ noteId: id, baseRev: 0, content: c, createdAt: 1, updatedAt: 2, ...extra });
  for (let i = 0; i < 3; i++) assert.equal((await s.call('POST', '/api/v1/push', { headers: AUTH, body: { notes: [note(`n${i}`, `c${i}`)] } })).status, 200);
  await s.call('POST', '/api/v1/push', { headers: AUTH, body: { pins: [{ noteId: 'n0', pinned: true, updatedAt: 5 }] } });
  const all = await s.call('GET', '/api/v1/changes', { headers: AUTH });
  assert.equal(all.status, 200);
  assert.equal(all.json.ok, true);
  assert.equal(all.json.cursor, 4);
  assert.equal(all.json.hasMore, false);
  assert.deepEqual(all.json.notes.map((n) => n.noteId), ['n0', 'n1', 'n2']);
  // 端到端确认置顶从变更流读出来是 true（UNION 列名错位时这里会是 false）
  assert.deepEqual(all.json.pins.map((p) => [p.noteId, p.pinned]), [['n0', true]]);
  assert.deepEqual(Object.keys(all.json.notes[0]).sort(), ['content', 'createdAt', 'deleted', 'deletedAt', 'noteId', 'rev', 'seq', 'updatedAt'].sort());
  for (const bad of ['-1', '1.5', 'abc', 'NaN']) {
    const r = await s.call('GET', `/api/v1/changes?since=${bad}`, { headers: AUTH });
    assert.equal(r.status, 400, `since=${bad}`);
    assert.equal(r.json.ok, false);
  }
  const from2 = await s.call('GET', '/api/v1/changes?since=2', { headers: AUTH });
  assert.deepEqual(from2.json.notes.map((n) => n.noteId), ['n2']);
  // upper：服务端此刻的最大 seq，客户端拿它和自己见过的最大 seq 比，判断服务端有没有从备份恢复过。
  // 不管 since 是多少、这一页有没有满，都是全库的上界，不是本页的
  assert.equal(all.json.upper, 4);
  assert.equal(from2.json.upper, 4);
  const paged = await s.call('GET', '/api/v1/changes?since=0&limit=2', { headers: AUTH });
  assert.equal(paged.json.hasMore, true);
  assert.equal(paged.json.cursor, 2);
  assert.equal(paged.json.upper, 4, '翻页时 upper 仍是全库上界');
  const empty = await start(); t.after(empty.close);
  assert.equal((await empty.call('GET', '/api/v1/changes', { headers: AUTH })).json.upper, 0, '空库 upper=0');
  // 客户端的游标比服务端的最大 seq 还大（服务端从备份恢复过）：不报错、返回空页，
  // upper 如实回报——客户端靠「upper < 本机见过的最大 seq」发现回滚
  const beyond = await s.call('GET', '/api/v1/changes?since=999', { headers: AUTH });
  assert.equal(beyond.status, 200);
  assert.deepEqual([beyond.json.cursor, beyond.json.hasMore, beyond.json.upper, beyond.json.notes], [999, false, 4, []]);
});

test('push：新建 / 更新 / 冲突 / error 逐条返回；置顶结果在 pins 里', async (t) => {
  const s = await start(); t.after(s.close);
  const note = (id, c, extra = {}) => ({ noteId: id, baseRev: 0, content: c, createdAt: 1, updatedAt: 2, ...extra });
  let r = await s.call('POST', '/api/v1/push', { headers: AUTH, body: { deviceId: 'mac-1', notes: [note('a', 'v1')] } });
  assert.equal(r.status, 200);
  assert.deepEqual(r.json, { ok: true, notes: [{ status: 'applied', noteId: 'a', rev: 1, seq: 1 }], pins: [] });
  // 同一批：一条正常更新、一条基于旧版本的冲突、一条非法
  r = await s.call('POST', '/api/v1/push', { headers: AUTH, body: {
    notes: [note('a', 'v2', { baseRev: 1 }), note('b', 'b1'), note('a', '基于旧的', { baseRev: 1 }), { noteId: 'bad/id' }],
    pins: [{ noteId: 'a', pinned: true, updatedAt: 10 }, { noteId: 'a', pinned: 'yes', updatedAt: 11 }],
  } });
  assert.equal(r.status, 200);
  assert.equal(r.json.ok, true);
  assert.deepEqual(r.json.notes.map((n) => n.status), ['applied', 'applied', 'conflict', 'error']);
  assert.equal(r.json.notes[2].serverNote.content, 'v2');
  assert.deepEqual(r.json.pins.map((p) => [p.status, p.pinned]), [['applied', true], ['error', undefined]]);
  assert.equal(s.store.getNote('a').rev, 2);
});

test('push 的请求体校验：非对象、字段类型错、超过条数上限、非 JSON、超过大小', async (t) => {
  const s = await start(); t.after(s.close);
  const note = (id) => ({ noteId: id, baseRev: 0, content: 'x', updatedAt: 1 });
  for (const body of [[], 'str', 42, { notes: {} }, { pins: 'x' }, { notes: Array.from({ length: 501 }, (_, i) => note(`n${i}`)) }]) {
    const r = await s.call('POST', '/api/v1/push', { headers: AUTH, body });
    assert.equal(r.status, 400, JSON.stringify(body).slice(0, 40));
    assert.equal(r.json.ok, false);
  }
  let r = await s.call('POST', '/api/v1/push', { headers: AUTH, raw: '{not json' });
  assert.equal(r.status, 400);
  // 正好 500 条可以
  r = await s.call('POST', '/api/v1/push', { headers: AUTH, body: { notes: Array.from({ length: 500 }, (_, i) => note(`ok${i}`)) } });
  assert.equal(r.status, 200);
  assert.equal(r.json.notes.every((n) => n.status === 'applied'), true);
  // 空 push 是合法的 no-op
  r = await s.call('POST', '/api/v1/push', { headers: AUTH, body: {} });
  assert.deepEqual(r.json, { ok: true, notes: [], pins: [] });
  r = await s.call('POST', '/api/v1/push', { headers: AUTH, body: { notes: Array.from({ length: 501 }, (_, i) => note(`m${i}`)) } });
  assert.equal(r.status, 400);
});

test('请求体超过 2 MiB：服务端停止读取并断开连接，服务不崩', async (t) => {
  const s = await start(); t.after(s.close);
  const big = JSON.stringify({ notes: [{ noteId: 'big', baseRev: 0, content: 'x'.repeat(MAX_BODY_BYTES + 10), updatedAt: 1 }] });
  // 超限后服务端不等整个请求体传完就 destroy 连接：客户端看到的是网络错误，或者碰巧先收到了 413。两种都算对
  let outcome;
  try {
    const r = await s.call('POST', '/api/v1/push', { headers: AUTH, raw: big });
    outcome = r.status;
  } catch (e) {
    outcome = `连接被断开（${e.cause?.code || e.message}）`;
  }
  assert.ok(outcome === 413 || String(outcome).startsWith('连接被断开'), `实际 ${outcome}`);
  assert.equal(s.store.getNote('big'), null, '超限的请求没有写入');
  assert.equal((await s.call('GET', '/api/v1/health', { headers: AUTH })).status, 200, '服务仍然正常');
});

test('未知路径 404；错误方法 404；响应头禁缓存', async (t) => {
  const s = await start(); t.after(s.close);
  assert.equal((await s.call('GET', '/api/v1/nope', { headers: AUTH })).status, 404);
  assert.equal((await s.call('POST', '/api/v1/health', { headers: AUTH, body: {} })).status, 404);
  assert.equal((await s.call('GET', '/', { headers: AUTH })).status, 404);
  const r = await s.call('GET', '/api/v1/health', { headers: AUTH });
  assert.equal(r.headers.get('cache-control'), 'no-store');
  assert.equal(r.headers.get('x-content-type-options'), 'nosniff');
});

test('token 配置不合法时拒绝启动', () => {
  assert.throws(() => createInsecureServerForTests({ store: Store.open(':memory:'), token: 'short', log: () => {} }), /64 位十六进制/);
  assert.throws(() => createInsecureServerForTests({ store: Store.open(':memory:'), token: undefined, log: () => {} }), /64 位十六进制/);
});
