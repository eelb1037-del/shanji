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
const env = { httpCalls: 0, netDown: false };
const j = (v) => JSON.stringify(v);
let serverBase = '';
const shanjiNative = {
  getEnv: () => j({ ok: true, notesDir: NOTES, appVersion: 'test' }),
  listDir: (dir) => j({ ok: true, entries: [...files.keys()].filter((p) => p.startsWith(`${dir}/`))
    .map((p) => ({ name: p.slice(dir.length + 1), isFile: true, mtimeMs: Date.now(), size: files.get(p).length })) }),
  stat: (p) => j({ ok: true, exists: files.has(p) }),
  readText: (p) => (files.has(p) ? j({ ok: true, content: files.get(p) }) : j({ ok: false, err: `ENOENT ${p}` })),
  writeText: (p, content) => { files.set(p, String(content)); return j({ ok: true }); },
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
  // 和 NativeBridge.httpRequest 一样：立刻返回，完成后经 window.__shanjiHapSyncHttp 回传双重编码的结果
  httpRequest: (requestId, method, url, token, body) => {
    env.httpCalls++;
    const deliver = (r) => globalThis.window.__shanjiHapSyncHttp(requestId, JSON.stringify(r));
    if (env.netDown) { setTimeout(() => deliver({ ok: false, status: 0, text: '', err: 'connect failed' }), 0); return j({ ok: true }); }
    const target = serverBase + url.replace(/^https?:\/\/[^/]+/, '');
    fetch(target, {
      method,
      headers: { Authorization: `Bearer ${token}`, Accept: 'application/json', ...(body !== null && body !== undefined ? { 'Content-Type': 'application/json' } : {}) },
      body: body === null || body === undefined ? undefined : body,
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
// syncSchedule 的 2 秒防抖：计时器真正触发时放行 armDebounce() 拿到的 Promise，比睡固定时长可靠
let debounceResolve = null;
const armDebounce = () => new Promise((r) => { debounceResolve = r; });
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
  setTimeout: (fn, ms, ...rest) => (ms === 2000 ? realSetTimeout(() => { fn(); debounceResolve?.(); }, ms, ...rest) : realSetTimeout(fn, ms, ...rest)),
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
