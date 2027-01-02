// 鸿蒙页面层（app.mjs）的端到端：假 DOM + 内存版原生桥，HTTP 打到进程内的真实 sync-server。
// app.mjs 平时只在真机的 WebView 里跑；这里把它整份 import 进来，用点击 / 输入事件驱动，
// 验证扫描、落盘、推送、冲突副本、置顶、删除、断网恢复这些接线——真机上只能靠手点。
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createInsecureServerForTests } from '../../sync-server/server.mjs';
import { Store } from '../../sync-server/store.mjs';

const TOKEN = 'c'.repeat(64);
const NOTES = '/notes';
const ID = 'welcome';                       // 没有 .shanji.json 时，welcome.txt 的 ID 就是文件名（v0 legacy）
const WELCOME = `${NOTES}/welcome.txt`;
const www = new URL('../entry/src/main/resources/rawfile/www/', import.meta.url);

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function until(cond, what, timeout = 8000) {
  const start = Date.now();
  while (!cond()) {
    if (Date.now() - start > timeout) throw new Error(`等待超时：${what}`);
    await sleep(10);
  }
}

// ---------- 假 DOM：只实现 app.mjs 用到的那一点 ----------
class El {
  constructor(id) {
    this.id = id; this.hidden = false; this.textContent = ''; this.value = ''; this.title = '';
    this.checked = false; this.disabled = false; this.placeholder = ''; this.innerHTML = '';
    this.className = ''; this.children = []; this.listeners = new Map(); this.dataset = {};
    this.style = { setProperty() {} };
    this.selectionStart = 0; this.selectionEnd = 0;
    this.classes = new Set();
    this.classList = {
      toggle: (c, on) => { if (on) this.classes.add(c); else this.classes.delete(c); },
      add: (c) => this.classes.add(c),
      remove: (c) => this.classes.delete(c),
    };
  }
  addEventListener(type, fn) { if (!this.listeners.has(type)) this.listeners.set(type, []); this.listeners.get(type).push(fn); }
  dispatch(type, init = {}) {
    const event = { target: this, preventDefault() {}, key: '', ...init };
    for (const fn of this.listeners.get(type) || []) fn(event);
  }
  replaceChildren() { this.children = []; }
  appendChild(child) { this.children.push(child); return child; }
  focus() {}
  setRangeText() {}
  closest() { return null; }
}

// ---------- 内存版原生桥 ----------
const files = new Map([[WELCOME, '欢迎\n正文\n']]);
const prefs = new Map();
const env = { httpCalls: 0, netDown: false, failPush: false, failWritePath: null };
const deliverCalls = [];
const j = (v) => JSON.stringify(v);
let serverBase = '';
const shanjiNative = {
  getEnv: () => j({ ok: true, notesDir: NOTES, appVersion: 'test' }),
  listDir: (dir) => j({ ok: true, entries: [...files.keys()].filter((p) => p.startsWith(`${dir}/`))
    .map((p) => ({ name: p.slice(dir.length + 1), isFile: true, mtimeMs: Date.now(), size: files.get(p).length })) }),
  stat: (p) => j({ ok: true, exists: files.has(p) }),
  readText: (p) => (files.has(p) ? j({ ok: true, content: files.get(p) }) : j({ ok: false, err: `ENOENT ${p}` })),
  writeText: (p, content) => {
    if (env.failWritePath && p === env.failWritePath) return j({ ok: false, err: `EIO ${p}` });
    files.set(p, String(content)); return j({ ok: true });
  },
  deleteFile: (p) => { files.delete(p); return j({ ok: true }); },
  ensureSample: () => j({ ok: true }),
  takeStartupPath: () => j({ ok: true, path: '' }),
  openExternal: () => j({ ok: true }),
  pick: () => '',
  getSyncToken: () => j({ ok: true, token: prefs.get('server-token') || '' }),
  setSyncToken: (token) => {
    if (token) prefs.set('server-token', token); else prefs.delete('server-token');
    return j({ ok: true });
  },
  // 和 NativeBridge.httpRequest 一样：没有请求体时页面传空串（不是 null），原生侧只 POST 时带 Content-Type
  httpRequest: (requestId, method, url, token, body) => {
    env.httpCalls++;
    assert.equal(typeof body, 'string', `httpRequest 的 body 必须是字符串（真机上 null 可能被转成 "null"）：${body}`);
    const payload = body.length > 0 ? body : null;
    deliverCalls.push({ method, hasBody: payload !== null });
    const deliver = (r) => globalThis.window.__shanjiHapSyncHttp(requestId, JSON.stringify(r));
    if (env.netDown || (env.failPush && method === 'POST')) { setTimeout(() => deliver({ ok: false, status: 0, text: '', err: 'connect failed' }), 0); return j({ ok: true }); }
    const target = serverBase + url.replace(/^https?:\/\/[^/]+/, '');
    fetch(target, {
      method,
      headers: { Authorization: `Bearer ${token}`, Accept: 'application/json', ...(payload !== null ? { 'Content-Type': 'application/json' } : {}) },
      body: payload === null ? undefined : payload,
    }).then(async (res) => deliver({ ok: true, status: res.status, text: await res.text() }))
      .catch((err) => deliver({ ok: false, status: 0, text: '', err: String(err) }));
    return j({ ok: true });
  },
};

const els = new Map();
// index.html 里带 hidden 属性的元素，初始就是隐藏的（fatal / welcome / settings …）
const hiddenAtStart = new Set([...fs.readFileSync(new URL('index.html', www), 'utf8').matchAll(/<\w+[^>]*\bid="([a-z-]+)"[^>]*\bhidden\b/g)].map((m) => m[1]));
const $ = (id) => { if (!els.has(id)) { const el = new El(id); el.hidden = hiddenAtStart.has(id); els.set(id, el); } return els.get(id); };
const storage = new Map();
const realSetInterval = globalThis.setInterval;
const realSetTimeout = globalThis.setTimeout;
// syncSchedule 的 2 秒防抖：计时器真正触发时放行 armDebounce() 拿到的 Promise，比睡固定时长可靠。
// 防抖会 clear 掉前一个定时器，所以每次有定时器真正触发时，把之前拿到的所有 Promise 都放行
const debounceWaiters = new Set();
const armDebounce = () => new Promise((r) => { debounceWaiters.add(r); });
Object.assign(globalThis, {
  window: globalThis,
  document: {
    getElementById: (id) => $(id),
    createElement: (tag) => new El(tag),
    querySelectorAll: () => [],
    addEventListener() {},
    documentElement: new El('html'),
  },
  addEventListener() {},
  confirm: () => true,
  setTimeout: (fn, ms, ...rest) => (ms === 2000 ? realSetTimeout(() => {
    fn();
    for (const r of debounceWaiters) r();
    debounceWaiters.clear();
  }, ms, ...rest) : realSetTimeout(fn, ms, ...rest)),
  // 30 秒轮询用真的 interval 但不阻止进程退出；测试里不等它
  setInterval: (fn, ms) => { const t = realSetInterval(fn, ms); t.unref(); return t; },
});
const fakeStorage = { getItem: (k) => (storage.has(k) ? storage.get(k) : null), setItem: (k, v) => storage.set(k, String(v)), removeItem: (k) => storage.delete(k) };
try { Object.defineProperty(globalThis, 'localStorage', { configurable: true, writable: true, value: fakeStorage }); }
catch { globalThis.localStorage = fakeStorage; }
globalThis.window.shanjiNative = shanjiNative;

const manifest = () => JSON.parse(files.get(`${NOTES}/.shanji.json`) || '{"notes":{}}');
const syncState = () => JSON.parse(files.get(`${NOTES}/.shanji-sync.json`) || 'null');
const syncStatus = () => $('sync-status');
/** 当前打开的笔记在夹具里的路径（页面把路径放在标题的 title 里） */
const currentPath = () => $('current-title').title;
/** 等防抖触发的这一轮同步跑完。fired 必须在触发动作之前用 armDebounce() 拿好 */
async function settle(fired) {
  await fired;
  await until(() => syncStatus().textContent === '↻ 同步中…', '防抖同步开始');
  await until(() => syncStatus().textContent !== '↻ 同步中…', '防抖同步结束');
}
async function typeAndSave(text) {
  $('editor').value = text;
  $('editor').dispatch('input');
  await until(() => $('save-status').textContent.startsWith('已保存'), `保存「${text}」`);
}
/** 模拟另一台设备直接推到服务器 */
async function otherPush(body) {
  const res = await fetch(`${serverBase}/api/v1/push`, {
    method: 'POST', headers: { Authorization: `Bearer ${TOKEN}`, 'Content-Type': 'application/json' }, body: JSON.stringify(body),
  });
  const json = await res.json();
  assert.equal(res.status, 200, JSON.stringify(json));
  return json;
}

test('鸿蒙页面整轮同步：启用 → 推 → 拉 → 冲突 → 置顶 → 删除 → 断网恢复 → 关闭', async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'shanji-sync-page-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const store = Store.open(path.join(dir, 't.db'));
  const { server } = createInsecureServerForTests({ store, token: TOKEN, log: () => {} });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  serverBase = `http://127.0.0.1:${server.address().port}`;
  t.after(() => new Promise((r) => { server.closeAllConnections?.(); server.close(r); }));

  // 模块一 import 就会 init()
  await import(new URL('app.mjs', www));
  await until(() => !$('fatal').hidden || $('save-status').textContent.includes('本地存储'), 'init 完成');
  if (!$('fatal').hidden) throw new Error(`页面 init 失败：${$('fatal').textContent}`);
  assert.equal(syncStatus().hidden, true, '没启用同步时状态栏不显示');
  assert.equal(files.has(`${NOTES}/.shanji-sync.json`), false, '没启用就不该写同步状态');
  assert.equal($('editor').value, '欢迎\n正文\n');

  console.log('1. 设置界面启用同步（Token 大写 → 归一成小写）');
  $('sync-enabled').checked = true;
  $('sync-url').value = `${serverBase}/`;           // 末尾斜杠要去掉
  $('sync-token').value = TOKEN.toUpperCase();
  $('sync-save').dispatch('click');
  assert.equal($('sync-message').textContent, '已保存，正在同步…');
  await until(() => !/正在同步|同步中/.test($('sync-message').textContent), '启用后的首轮同步');
  assert.equal($('sync-message').classes.has('error'), false, $('sync-message').textContent);
  assert.equal(prefs.get('server-token'), TOKEN, 'Token 存进原生 preferences');
  assert.equal(JSON.parse(storage.get('shanji-hap-sync-config-v1')).serverURL, `${serverBase}/`, '配置按原样存，归一发生在用时');
  assert.equal(syncState().notes[ID].rev, 1);
  assert.equal(store.getNote(ID).content, '欢迎\n正文\n', '本地笔记推到了服务器');
  assert.match(syncStatus().textContent, /^↻ 已同步/);

  console.log('2. 服务端改 → 切回前台拉下来，编辑器里的正文跟着换');
  await otherPush({ deviceId: 'other', notes: [{ noteId: ID, baseRev: 1, content: '欢迎\n服务端改的\n', createdAt: null, updatedAt: Date.now(), deleted: false }], pins: [] });
  await window.__shanjiHapForeground();
  assert.equal(files.get(WELCOME), '欢迎\n服务端改的\n');
  assert.equal($('editor').value, '欢迎\n服务端改的\n');
  assert.equal(syncState().notes[ID].rev, 2);

  console.log('3. 本地改 → 自动保存 → 2 秒防抖后自动推（不用手动触发）');
  const fired3 = armDebounce();
  await typeAndSave('欢迎\n鸿蒙改的\n');
  await settle(fired3);
  assert.equal(store.getNote(ID).content, '欢迎\n鸿蒙改的\n');
  assert.equal(store.getNote(ID).rev, 3);

  console.log('4. 连改两次 → 第二次直接推上去（本机自己的回声不算远端改动）');
  const fired4 = armDebounce();
  await typeAndSave('欢迎\n鸿蒙离线改的\n');
  await settle(fired4);
  assert.equal(files.get(WELCOME), '欢迎\n鸿蒙离线改的\n', '本体就是第二次的内容，没有被回退');
  assert.equal([...files.keys()].some((p) => p.includes('冲突副本')), false, '自己的回声不产生冲突副本');
  assert.equal(store.getNote(ID).content, '欢迎\n鸿蒙离线改的\n');
  assert.equal(store.getNote(ID).rev, 4);

  console.log('5. 本地改了还没来得及推（2 秒防抖内），服务端也改了 → 冲突副本，本体接服务端，副本也推上去');
  await typeAndSave('欢迎\n鸿蒙又改的\n');
  await otherPush({ deviceId: 'other', notes: [{ noteId: ID, baseRev: 4, content: '欢迎\n服务端又改的\n', createdAt: null, updatedAt: Date.now(), deleted: false }], pins: [] });
  await window.__shanjiHapForeground();
  assert.equal(files.get(WELCOME), '欢迎\n服务端又改的\n', '本体接了服务端版本');
  const copyFile = [...files.keys()].find((p) => p.includes('（冲突副本）'));
  assert.ok(copyFile, `应有冲突副本文件：${[...files.keys()]}`);
  assert.equal(files.get(copyFile), '欢迎（冲突副本）\n鸿蒙又改的\n');
  const copyId = Object.keys(manifest().notes).find((k) => manifest().notes[k].file === copyFile.slice(NOTES.length + 1));
  assert.ok(copyId && copyId !== ID, '冲突副本登记进了清单，且是新 ID');
  assert.equal(store.getNote(copyId).content, '欢迎（冲突副本）\n鸿蒙又改的\n', '冲突副本推到了服务器');
  assert.equal(syncState().notes[copyId].rev, 1);
  assert.equal(syncState().notes[ID].rev, 5);
  assert.equal($('editor').value, '欢迎\n服务端又改的\n');
  const callsBefore = env.httpCalls;
  await window.__shanjiHapForeground();
  assert.equal(env.httpCalls - callsBefore, 1, '没有变化的一轮只有一次 changes 请求');

  console.log('6. 置顶：本地点一下 → 推；服务端取消 → 本地跟随');
  const fired5 = armDebounce();
  $('toggle-pin').dispatch('click');
  assert.deepEqual(JSON.parse(files.get(`${NOTES}/.pins.json`)), [ID]);
  await settle(fired5);
  assert.equal(store.changesSince(0).pins.find((p) => p.noteId === ID)?.pinned, true, '置顶推到了服务器');
  await otherPush({ deviceId: 'other', notes: [], pins: [{ noteId: ID, pinned: false, updatedAt: Date.now() + 1000 }] });
  await window.__shanjiHapForeground();
  assert.deepEqual(JSON.parse(files.get(`${NOTES}/.pins.json`)), [], '服务端取消了置顶，本地跟上');
  assert.equal($('toggle-pin').textContent, '☆');

  console.log('7. 服务端删除当前这篇 → 本地删掉，编辑器切到剩下的那篇');
  await otherPush({ deviceId: 'other', notes: [{ noteId: ID, baseRev: 5, content: '', createdAt: null, updatedAt: Date.now(), deleted: true }], pins: [] });
  await window.__shanjiHapForeground();
  assert.equal(files.has(WELCOME), false);
  assert.equal(manifest().notes[ID], undefined, '清单里也删了');
  assert.equal($('editor').value, '欢迎（冲突副本）\n鸿蒙又改的\n', '切到了冲突副本');
  assert.equal(syncState().notes[ID].deleted, true);

  console.log('8. 断网时同步失败：状态栏红字，不丢本地；网络回来后切回前台就恢复');
  const fired7 = armDebounce();      // 新建和随后的保存各排一次防抖，后者覆盖前者
  $('new-note').dispatch('click');
  await until(() => [...files.keys()].some((p) => /note-[^/]+\.txt$/.test(p)), '新建笔记');
  await typeAndSave('断网时写的\n');
  const newFile = [...files.keys()].find((p) => /note-[^/]+\.txt$/.test(p));
  const newId = Object.keys(manifest().notes).find((k) => manifest().notes[k].file === newFile.slice(NOTES.length + 1));
  env.netDown = true;
  const realError = console.error;
  console.error = () => {};
  await settle(fired7);
  console.error = realError;
  assert.equal(syncStatus().textContent, '↻ 同步失败');
  assert.ok(syncStatus().title, '失败原因放在 title 里');
  assert.equal(syncStatus().classes.has('error'), true);
  assert.equal(files.get(newFile), '断网时写的\n', '本地内容不受影响');
  assert.equal(store.getNote(newId), null, '没推出去');
  env.netDown = false;
  await window.__shanjiHapForeground();
  assert.equal(store.getNote(newId).content, '断网时写的\n');
  assert.match(syncStatus().textContent, /^↻ 已同步/);
  assert.equal(syncStatus().classes.has('error'), false);

  console.log('9. 本地删除 → 推墓碑');
  const fired8 = armDebounce();
  $('delete-note').dispatch('click');
  await until(() => manifest().notes[newId] === undefined, '本地删除');
  await settle(fired8);
  assert.equal(store.getNote(newId).deleted, true);
  assert.equal(store.getNote(copyId).deleted, false, '只删了当前这篇');

  console.log('9b. 断网时的删除和置顶：推送失败不能把状态记成「已确认」，网络回来后要补推');
  // 再建一篇并推上去，然后断网删它
  const fired9b = armDebounce();
  $('new-note').dispatch('click');
  await until(() => [...files.keys()].filter((p) => /note-[^/]+\.txt$/.test(p)).length === 1, '新建第二篇');
  await typeAndSave('断网时删的\n');
  await settle(fired9b);
  const file9b = [...files.keys()].find((p) => /note-[^/]+\.txt$/.test(p));
  const id9b = Object.keys(manifest().notes).find((k) => manifest().notes[k].file === file9b.slice(NOTES.length + 1));
  assert.equal(store.getNote(id9b)?.content, '断网时删的\n', '先推上去');
  // 断网状态下：删除 + 给冲突副本置顶，然后等一次防抖（两个动作共用同一个防抖定时器）
  env.netDown = true;
  console.error = () => {};
  const firedFail = armDebounce();
  $('delete-note').dispatch('click');
  await until(() => manifest().notes[id9b] === undefined, '断网时本地删除');
  $('toggle-pin').dispatch('click');                       // 此时当前笔记是冲突副本
  await settle(firedFail);
  console.error = realError;
  assert.equal(syncStatus().textContent, '↻ 同步失败');
  assert.equal(syncState().notes[id9b]?.deleted, false, '状态文件里仍是未删除（墓碑要等推送成功才记）');
  assert.notEqual(syncState().pins[copyId]?.pinned, true, '状态文件里没有把置顶记成已确认');
  assert.equal(store.getNote(id9b).deleted, false, '服务端上还没删');
  env.netDown = false;
  await window.__shanjiHapForeground();
  assert.equal(store.getNote(id9b).deleted, true, '恢复后删除补推上去了');
  assert.equal(store.changesSince(0).pins.find((p) => p.noteId === copyId)?.pinned, true, '恢复后置顶补推上去了');
  assert.equal(syncState().notes[id9b].deleted, true, '状态这时才记成墓碑');

  console.log('9c. 服务端从备份恢复（库被回滚）：检测到后从头拉、笔记重新推上去');
  const seqBefore = store.health().cursor;
  // 用一个新的空库模拟「服务端回滚」：直接把 store 换掉做不到，这里关掉旧服务端、起一个新的
  await new Promise((r) => { server.closeAllConnections?.(); server.close(r); });
  const store2 = Store.open(path.join(dir, 'rollback.db'));
  const s2 = createInsecureServerForTests({ store: store2, token: TOKEN, log: () => {} });
  await new Promise((r) => s2.server.listen(0, '127.0.0.1', r));
  serverBase = `http://127.0.0.1:${s2.server.address().port}`;
  t.after(() => new Promise((r) => { s2.server.closeAllConnections?.(); s2.server.close(r); }));
  // 页面的配置里存的是旧地址：更新配置指向新服务端（同一个「服务器」恢复后的样子）
  storage.set('shanji-hap-sync-config-v1', JSON.stringify({ enabled: true, serverURL: serverBase }));
  assert.equal(store2.health().cursor, 0, '新库是空的');
  assert.ok(seqBefore > 0, `旧库有数据（seq=${seqBefore}）`);
  await window.__shanjiHapForeground();
  assert.equal(store2.getNote(copyId)?.content, '欢迎（冲突副本）\n鸿蒙又改的\n', '回滚后本地笔记重新推上去了');
  assert.equal(syncState().cursor <= store2.health().cursor, true, '本地游标不超过服务端 seq');
  // 回滚恢复后 maxSeqSeen 必须下调到新服务端的 seq，不能还卡在旧库的 seqBefore 导致以后每轮全量重拉
  assert.equal(syncState().maxSeqSeen, store2.health().cursor, `回滚后 maxSeqSeen 下调到新基线（${syncState().maxSeqSeen} === ${store2.health().cursor}）`);
  assert.match(syncStatus().textContent, /^↻ 已同步/);
  // 上面那段回滚，maxSeqSeen 可能是从拉取侧跟上的（本机拉过其它设备的变更）。
  // 只推不拉的设备（单设备用户的典型情况）拉取侧永远看不到自己的变更，只能靠推送响应里的 seq。
  // 把状态里的 maxSeqSeen 压到「回滚前最后一次拉取的 cursor」，再回滚一次：这时只有推送侧跟上才能发现
  const st = syncState();
  assert.ok(st.maxSeqSeen >= store2.health().cursor, `推送侧把 maxSeqSeen 跟上来了（${st.maxSeqSeen} ≥ ${store2.health().cursor}）`);
  await new Promise((r) => { s2.server.closeAllConnections?.(); s2.server.close(r); });
  const store3 = Store.open(path.join(dir, 'rollback2.db'));
  const s3 = createInsecureServerForTests({ store: store3, token: TOKEN, log: () => {} });
  await new Promise((r) => s3.server.listen(0, '127.0.0.1', r));
  serverBase = `http://127.0.0.1:${s3.server.address().port}`;
  t.after(() => new Promise((r) => { s3.server.closeAllConnections?.(); s3.server.close(r); }));
  storage.set('shanji-hap-sync-config-v1', JSON.stringify({ enabled: true, serverURL: serverBase }));
  // 新建一篇并推上去（服务端 seq 1，本机游标还是 0：从没拉到过任何变更）
  const firedPush = armDebounce();
  $('new-note').dispatch('click');
  await until(() => files.get(currentPath()) === '', '新建一篇');
  await typeAndSave('只推不拉\n');
  await settle(firedPush);
  // 「只推不拉」的窗口：推送之后、下一次拉取之前。这个窗口里回滚，upper 检测只能靠推送响应里的 seq。
  // 本机的 maxSeqSeen 是累积的（之前的服务端已顶到 14），所以要让新库的 seq 超过它才有区分力
  const floor = syncState().maxSeqSeen;
  for (let i = 0; i < floor + 2; i++) await store3.applyNote({ noteId: `filler-${i}`, baseRev: 0, content: `f${i}`, createdAt: null, updatedAt: 1, deleted: false });
  const firedPush2 = armDebounce();
  $('new-note').dispatch('click');
  await until(() => files.get(currentPath()) === '', '新建一篇');
  await typeAndSave('只推不拉 第二篇\n');
  await settle(firedPush2);
  const mine = store3.getNote(Object.keys(manifest().notes).find((k) => manifest().notes[k].file === currentPath().slice(NOTES.length + 1)));
  assert.ok(mine.seq > floor, `这一推的 seq 超过了之前的 maxSeqSeen（${mine.seq} > ${floor}）`);
  // 这一轮同步在推之前拉过了（filler 都进来了），但 maxSeqSeen 必须覆盖到「自己这一推」的 seq：
  // 拉取时的 upper 是推之前的值，比它小
  const upperAtPull = mine.seq - 1;
  assert.ok(syncState().maxSeqSeen >= mine.seq, `maxSeqSeen 从推送响应跟上（${syncState().maxSeqSeen} ≥ ${mine.seq}；拉取时的 upper 只有 ${upperAtPull}）`);
  await new Promise((r) => { s3.server.closeAllConnections?.(); s3.server.close(r); });
  const store4 = Store.open(path.join(dir, 'rollback3.db'));
  const s4 = createInsecureServerForTests({ store: store4, token: TOKEN, log: () => {} });
  await new Promise((r) => s4.server.listen(0, '127.0.0.1', r));
  serverBase = `http://127.0.0.1:${s4.server.address().port}`;
  t.after(() => new Promise((r) => { s4.server.closeAllConnections?.(); s4.server.close(r); }));
  storage.set('shanji-hap-sync-config-v1', JSON.stringify({ enabled: true, serverURL: serverBase }));
  await window.__shanjiHapForeground();
  assert.equal(store4.getNote(copyId)?.content, '欢迎（冲突副本）\n鸿蒙又改的\n', '只推不拉的设备：回滚也能发现，笔记重新推上去');
  assert.ok(store4.health().cursor >= 2, `全部推回来了（seq=${store4.health().cursor}）`);

  console.log('9d. 推送请求已发出但失败：墓碑不能提前写进状态（执行层）');
  // 新建一篇并推上去，然后只让 push 失败、changes 正常——状态落盘发生在 push 之前，墓碑必须等 applied
  const fired9d = armDebounce();
  $('new-note').dispatch('click');
  await until(() => files.get(currentPath()) === '', '新建一篇');
  await typeAndSave('推送失败时删的\n');
  await settle(fired9d);
  const file9d = currentPath();
  const id9d = Object.keys(manifest().notes).find((k) => manifest().notes[k].file === file9d.slice(NOTES.length + 1));
  assert.equal(store4.getNote(id9d)?.content, '推送失败时删的\n', '先推上去');
  env.failPush = true;
  console.error = () => {};
  const firedFail2 = armDebounce();
  $('delete-note').dispatch('click');
  await until(() => manifest().notes[id9d] === undefined, '本地删除');
  await settle(firedFail2);
  console.error = realError;
  assert.equal(syncState().notes[id9d]?.deleted, false, 'push 失败后状态里仍是未删除');
  assert.equal(syncState().notes[id9d]?.rev, 1, 'rev 也没动');
  env.failPush = false;
  await window.__shanjiHapForeground();
  assert.equal(store4.getNote(id9d).deleted, true, '恢复后墓碑补推上去');

  console.log('9e. 服务端回了 conflict 且 serverNote 为空（它从没见过这篇）：rev 归零重推');
  const fired9e = armDebounce();
  $('new-note').dispatch('click');
  await until(() => files.get(currentPath()) === '', '新建一篇');
  await typeAndSave('归零重推\n');
  await settle(fired9e);
  const file9e = currentPath();
  const id9e = Object.keys(manifest().notes).find((k) => manifest().notes[k].file === file9e.slice(NOTES.length + 1));
  assert.equal(store4.getNote(id9e)?.rev, 1);
  // 服务端丢了这篇，但 seq 更大（别的设备还在推），且不回 upper 的老服务端 / 回滚到更新的备份：客户端发现不了
  await store4.db.prepare('DELETE FROM notes WHERE note_id = ?').run(id9e);
  await store4.db.prepare("UPDATE meta SET value = value + 10 WHERE key = 'seq'").run();
  await typeAndSave('归零重推\n改过的\n');
  const fired9e2 = armDebounce();
  await settle(fired9e2);
  // 第一轮被拒（baseRev=1）、归零；第二轮 baseRev=0 重推成功
  await window.__shanjiHapForeground();
  assert.equal(store4.getNote(id9e)?.content, '归零重推\n改过的\n', '归零后重推上去了');
  assert.equal(syncState().notes[id9e].rev, store4.getNote(id9e).rev, '状态里的 rev 和服务端对齐');

  console.log('9f. 正在编辑（有未保存草稿）的笔记来了远端更新：本轮跳过，游标卡住；保存后恰好一份冲突副本');
  $('new-note').dispatch('click');
  await until(() => files.get(currentPath()) === '', '新建一篇');
  await typeAndSave('编辑中\n初始\n');
  const fired9f = armDebounce();
  await settle(fired9f);
  const file9f = [...files.keys()].find((p) => /note-[^/]+\.txt$/.test(p) && files.get(p) === '编辑中\n初始\n');
  const id9f = Object.keys(manifest().notes).find((k) => manifest().notes[k].file === file9f.slice(NOTES.length + 1));
  const rev9f = store4.getNote(id9f).rev;
  // 磁盘上先有一版已保存的本地改动（还没推）：这次保存排的防抖还没到
  const firedSave = armDebounce();
  await typeAndSave('编辑中\n保存过的一版\n');
  // 然后又开始打字（350ms 后才会自动存盘）：这 350ms 就是「正在编辑且有未保存草稿」的窗口
  $('editor').value = '编辑中\n保存过的一版\n正在打的字\n';
  $('editor').dispatch('input');
  assert.notEqual($('editor').value, files.get(file9f), '此刻编辑框里有没存盘的字');
  await otherPush({ deviceId: 'other', notes: [{ noteId: id9f, baseRev: rev9f, content: '编辑中\n远端改的\n', createdAt: null, updatedAt: Date.now(), deleted: false }], pins: [] });
  const remoteSeq = store4.getNote(id9f).seq;
  const cursorBefore = syncState().cursor;
  assert.ok(cursorBefore < remoteSeq, `本地游标在远端变更之前（${cursorBefore} < 远端 seq ${remoteSeq}）`);
  await window.__shanjiHapForeground();
  assert.equal(files.get(file9f), '编辑中\n保存过的一版\n', '磁盘文件没被碰');
  assert.equal($('editor').value, '编辑中\n保存过的一版\n正在打的字\n', '草稿还在');
  assert.equal([...files.keys()].some((p) => p.includes('编辑中（冲突副本）')), false, '没有生成冲突副本');
  assert.equal(syncState().cursor, remoteSeq - 1, `游标卡在远端变更之前（没越过它）：${syncState().cursor} / 远端 seq ${remoteSeq}`);
  assert.equal(store4.getNote(id9f).rev, rev9f + 1, '服务端没被本地覆盖');
  // 等自动保存把草稿存盘、防抖触发：本地变 dirty → 走冲突，恰好一份副本
  await until(() => files.get(file9f) === '编辑中\n保存过的一版\n正在打的字\n', '草稿存盘');
  await settle(firedSave);
  await window.__shanjiHapForeground();
  const copies9f = [...files.keys()].filter((p) => p.includes('编辑中（冲突副本）'));
  assert.equal(copies9f.length, 1, `恰好一份冲突副本（${copies9f.length} 份）`);
  assert.equal(files.get(copies9f[0]), '编辑中（冲突副本）\n保存过的一版\n正在打的字\n');
  assert.equal(files.get(file9f), '编辑中\n远端改的\n', '本体接了远端');

  console.log('9g. 远端新笔记落盘时正文写失败：清单里不能留悬空记录');
  env.failWritePath = `${NOTES}/悬空检查.txt`;
  console.error = () => {};
  await otherPush({ deviceId: 'other', notes: [{ noteId: 'dangling-check', baseRev: 0, content: '悬空检查\n正文\n', createdAt: null, updatedAt: Date.now(), deleted: false }], pins: [] });
  await window.__shanjiHapForeground();
  console.error = realError;
  env.failWritePath = null;
  assert.equal(syncStatus().textContent, '↻ 同步失败', '这一轮报失败');
  assert.equal(manifest().notes['dangling-check'], undefined, `清单里没有悬空记录：${JSON.stringify(manifest().notes['dangling-check'])}`);
  await window.__shanjiHapForeground();
  assert.equal(files.get(`${NOTES}/悬空检查.txt`), '悬空检查\n正文\n', '下一轮重试成功');

  console.log('10. 关掉同步：状态栏隐藏，之后的编辑不再联网');
  $('sync-enabled').checked = false;
  $('sync-save').dispatch('click');
  assert.equal($('sync-message').textContent, '已保存，同步已关闭');
  assert.equal(syncStatus().hidden, true);
  const callsAtOff = env.httpCalls;
  await typeAndSave('关闭同步后改的\n');
  await sleep(2600);
  assert.equal(env.httpCalls, callsAtOff, '关闭后没有任何请求');
});
