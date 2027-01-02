import {
  baseName, noteTitle, noteSnippet, noteMatches, sortNotes, markdownToHtml,
} from './core.mjs';
import {
  MANIFEST_FILE, PINS_FILE, resolveVault, serializeManifest, markManifestSaved,
  allocateNoteId, registerVaultNote, unregisterVaultNote, migrateLegacyPins, serializePins,
} from './vault.mjs';
import {
  SYNC_PROTOCOL, initialState, parseState, serializeState, computePlan, makeClient,
  contentHash, fileNameFor, conflictContent, SyncError,
} from './sync.mjs';

const N = window.shanjiNative;
const $ = (id) => document.getElementById(id);
const editor = $('editor');
const preview = $('preview');
const state = {
  env: null,
  notesDir: '',
  notes: [],
  vault: null,
  legacyPins: [],
  current: null,
  content: '',
  dirty: false,
  preview: false,
  pins: new Set(),
  saveTimer: null,
  saveSeq: 0,
  config: { theme: 'warm', fontSize: 18, lineHeight: 1.7 },
};
const pickCallbacks = new Map();
const CONFIG_KEY = 'shanji-hap-config-v1';
const PINS_KEY = 'shanji-hap-pins-v1';

function parse(raw, fallback = {}) {
  if (raw && typeof raw === 'object') return raw;
  try { return JSON.parse(String(raw || '')); } catch { return fallback; }
}
function native(method, ...args) {
  if (!N || typeof N[method] !== 'function') throw new Error(`原生接口不可用：${method}`);
  return parse(N[method](...args));
}
function requireOk(result) {
  if (!result || result.ok !== true) throw new Error(result?.err || '文件操作失败');
  return result;
}
function setStatus(text, error = false) {
  $('save-status').textContent = text;
  $('save-status').classList.toggle('error', !!error);
}
function nowTime(ms) {
  const d = ms ? new Date(ms) : new Date();
  return `${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}`;
}
function formatDate(ms) {
  if (!ms) return '';
  const d = new Date(ms);
  return `${d.getMonth() + 1}-${d.getDate()} ${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}`;
}
function dirName(path) {
  const p = String(path || '').replace(/\/+$/, '');
  const i = p.lastIndexOf('/');
  return i <= 0 ? '/' : p.slice(0, i);
}
function normalizePath(path) {
  const out = [];
  for (const part of String(path || '').replace(/\\/g, '/').split('/')) {
    if (!part || part === '.') continue;
    if (part === '..') out.pop();
    else out.push(part);
  }
  return '/' + out.join('/');
}
function notePath(file) {
  return `${state.notesDir.replace(/\/+$/, '')}/${file}`;
}
function readOptionalText(path) {
  const st = requireOk(native('stat', path));
  if (!st.exists) return null;
  return requireOk(native('readText', path)).content || '';
}
function persistManifest() {
  if (!state.vault) throw new Error('Vault 尚未初始化');
  // writeText 在 NativeBridge 中采用同目录临时文件、完整写入、fsync 和原子替换。
  requireOk(native('writeText', notePath(MANIFEST_FILE), serializeManifest(state.vault)));
  markManifestSaved(state.vault);
}
function persistPins(nextPins) {
  if (!state.vault) throw new Error('Vault 尚未初始化');
  // 先将可能随机恢复的 ID 固定到清单，避免写出只存在于本次内存中的置顶 ID。
  if (state.vault.formatVersion === 0 || state.vault.dirty) persistManifest();
  requireOk(native('writeText', notePath(PINS_FILE), serializePins(nextPins, state.notes, state.vault.records)));
  state.pins = new Set(nextPins);
  try { localStorage.removeItem(PINS_KEY); } catch {}
  state.legacyPins = [];
}
function unusedNoteFile(preferred) {
  const original = baseName(preferred).replace(/[\/\\\0]/g, '_');
  const stem = original.replace(/\.txt$/i, '') || 'note';
  const used = new Set([
    ...state.notes.map((note) => note.file || note.name),
    ...Object.values(state.vault?.records || {}).map((record) => record.file),
  ]);
  let file = `${stem}.txt`;
  let suffix = 2;
  while (used.has(file) || requireOk(native('stat', notePath(file))).exists) {
    file = `${stem}-${suffix}.txt`;
    suffix += 1;
  }
  return file;
}
function localResource(src) {
  const raw = String(src || '').trim();
  if (!raw || raw.startsWith('#')) return '';
  const absolute = raw.startsWith('/') ? normalizePath(raw) : normalizePath(dirName(state.current?.path || state.notesDir) + '/' + raw);
  return `/api/local/${encodeURIComponent(absolute)}`;
}
function currentContent() { return editor.value; }
function wordCount() { $('word-count').textContent = `${currentContent().trim().length} 字`; }

function loadConfig() {
  try {
    const raw = JSON.parse(localStorage.getItem(CONFIG_KEY) || '{}');
    if (raw && typeof raw === 'object') Object.assign(state.config, raw);
  } catch {}
  try {
    const pins = JSON.parse(localStorage.getItem(PINS_KEY) || '[]');
    state.legacyPins = Array.isArray(pins) ? pins : [];
  } catch { state.legacyPins = []; }
}
function saveConfig() {
  try { localStorage.setItem(CONFIG_KEY, JSON.stringify(state.config)); } catch {}
}
function applyConfig() {
  document.documentElement.dataset.theme = state.config.theme;
  document.documentElement.style.setProperty('--editor-font-size', `${state.config.fontSize}px`);
  document.documentElement.style.setProperty('--editor-line-height', String(state.config.lineHeight));
  $('theme-select').value = state.config.theme;
  $('font-size').value = String(state.config.fontSize);
  $('line-height').value = String(state.config.lineHeight);
  $('font-size-value').textContent = `${state.config.fontSize}px`;
  $('line-height-value').textContent = Number(state.config.lineHeight).toFixed(1);
}

function renderList() {
  const query = $('search').value;
  const notes = sortNotes(state.notes.filter((n) => noteMatches(query, n.path, n.content)), state.pins);
  const list = $('note-list');
  list.replaceChildren();
  $('list-empty').hidden = notes.length > 0;
  $('note-count').textContent = `${state.notes.length} 篇笔记`;
  for (const note of notes) {
    const item = document.createElement('div');
    item.className = 'note-item' + (state.current?.id === note.id ? ' active' : '');
    item.addEventListener('click', () => openNote(note.id).catch((e) => setStatus(e.message, true)));

    const title = document.createElement('div');
    title.className = 'note-title';
    if (state.pins.has(note.id)) {
      const pin = document.createElement('span');
      pin.className = 'pin-mark';
      pin.textContent = '★';
      title.appendChild(pin);
    }
    const text = document.createElement('span');
    text.textContent = noteTitle(note.path, note.content);
    title.appendChild(text);
    item.appendChild(title);

    const snippet = document.createElement('div');
    snippet.className = 'note-snippet';
    snippet.textContent = noteSnippet(note.content) || '（空白笔记）';
    item.appendChild(snippet);
    const date = document.createElement('div');
    date.className = 'note-date';
    date.textContent = formatDate(note.mtimeMs);
    item.appendChild(date);
    list.appendChild(item);
  }
  updatePinButton();
}

function updatePinButton() {
  const pinned = state.current && state.pins.has(state.current.id);
  $('toggle-pin').textContent = pinned ? '★' : '☆';
  $('toggle-pin').classList.toggle('active', !!pinned);
  $('toggle-pin').title = pinned ? '取消置顶' : '置顶';
}

function renderPreview() {
  preview.innerHTML = markdownToHtml(state.content, { resolveResource: localResource });
}
function applyViewMode() {
  editor.hidden = state.preview;
  preview.hidden = !state.preview;
  $('toggle-preview').textContent = state.preview ? '编辑' : '预览';
  $('toggle-preview').classList.toggle('active', state.preview);
  if (state.preview) renderPreview();
}

async function refreshNotes() {
  let result = requireOk(native('listDir', state.notesDir));
  let entries = result.entries || [];
  // 和 resolveVault 的扫描同一口径（只认小写 .txt）：库里只有 NOTE.TXT 时扫描不出笔记，这里也得算「没有笔记」，
  // 否则既不建示例、又什么都不显示
  const createdSample = !entries.some((e) => e.isFile && /\.txt$/.test(e.name));
  if (createdSample) {
    requireOk(native('ensureSample'));
    result = requireOk(native('listDir', state.notesDir));
    entries = result.entries || [];
  }
  const manifestText = readOptionalText(notePath(MANIFEST_FILE));
  const vault = resolveVault({ entries, manifestText, extensions: ['txt'] });
  const notes = [];
  for (const located of vault.notes) {
    const entry = located.entry;
    const path = notePath(located.file);
    const old = state.notes.find((n) => n.id === located.id) || state.notes.find((n) => n.path === path);
    let content = old?.content || '';
    if (!(state.current?.path === path && state.dirty)) {
      const read = native('readText', path);
      if (read.ok) content = read.content || '';
    }
    notes.push({
      id: located.id, file: located.file, createdAt: located.createdAt,
      path, name: located.file, mtimeMs: entry.mtimeMs || 0,
      size: entry.size || 0, content,
    });
  }
  state.vault = vault;
  state.notes = notes;
  if (createdSample) {
    // 仅原生桥刚创建的样本立即分配新 ID；已有 welcome.txt 仍走 v0 legacy 读取。
    for (const note of notes) {
      const oldId = note.id;
      const id = allocateNoteId(vault);
      const createdAt = Date.now();
      unregisterVaultNote(vault, oldId);
      registerVaultNote(vault, { id, file: note.file, createdAt });
      note.id = id;
      note.createdAt = createdAt;
    }
    persistManifest();
  }
  // 第 4 个参数是完整清单：共享库里 macOS 的 .md 笔记 HAP 不加载（notes 里没有），但它们的置顶要保留
  const diskPins = migrateLegacyPins(readOptionalText(notePath(PINS_FILE)), notes, state.notesDir, vault.records);
  const legacyPins = migrateLegacyPins(state.legacyPins, notes, state.notesDir, vault.records);
  state.pins = new Set([...new Set([...diskPins, ...legacyPins])].sort());
  renderList();
}

async function openNote(idOrPath) {
  if (!idOrPath) return;
  await saveCurrent();
  const note = state.notes.find((n) => n.id === idOrPath || n.path === idOrPath);
  if (!note) return importNoteFromPath(idOrPath);
  const read = native('readText', note.path);
  requireOk(read);
  state.current = { id: note.id, path: note.path, savedContent: read.content || '' };
  state.content = read.content || '';
  note.content = state.content;
  editor.value = state.content;
  state.dirty = false;
  state.config.lastSelectedNoteId = note.id;
  saveConfig();
  $('welcome').hidden = true;
  $('current-title').textContent = noteTitle(note.path, state.content);
  $('current-title').title = note.path;
  renderList();
  applyViewMode();
  wordCount();
}

async function saveCurrent() {
  if (!state.current || !state.dirty) return;
  const id = state.current.id;
  const path = state.current.path;
  const oldContent = state.current.savedContent ?? '';
  const content = currentContent();
  const seq = ++state.saveSeq;
  let bodyWritten = false;
  let manifestRequired = false;
  setStatus('保存中…');
  try {
    const registeredFile = state.vault?.records[id]?.file;
    if (!registeredFile || notePath(registeredFile) !== path) {
      throw new Error('笔记的清单 ID 与文件映射已被外部改变，未覆盖正文');
    }
    const diskBefore = requireOk(native('readText', path));
    if ((diskBefore.content || '') !== oldContent) throw new Error('磁盘上的笔记已被外部修改，未覆盖正文');
    requireOk(native('writeText', path, content));
    bodyWritten = true;
    manifestRequired = state.vault.formatVersion === 0 || state.vault.dirty;
    if (manifestRequired) persistManifest();
    if (seq !== state.saveSeq || state.current?.id !== id) return;
    state.current.savedContent = content;
    state.content = content;
    state.dirty = false;
    const note = state.notes.find((n) => n.id === id);
    if (note) { note.content = content; note.mtimeMs = Date.now(); note.size = content.length; }
    setStatus(`已保存 ${nowTime()}`);
    renderList();
    syncSchedule();
  } catch (err) {
    let message = err.message || String(err);
    // 清单失败时尽力回滚刚写的正文；回滚也失败则如实告知，绝不显示保存成功。
    if (bodyWritten && manifestRequired && state.current?.id === id) {
      const latest = native('readText', path);
      if (latest.ok && (latest.content || '') === content) {
        try { requireOk(native('writeText', path, oldContent)); }
        catch (rollbackError) { message += '；正文已写入且回滚旧正文失败'; }
      } else {
        message += '；检测到正文已被外部改变，未执行回滚覆盖';
      }
    }
    setStatus(`保存失败：${message}`, true);
    throw err;
  }
}
function scheduleSave() {
  if (!state.current) return;
  state.dirty = true;
  state.content = currentContent();
  const note = state.notes.find((n) => n.path === state.current.path);
  if (note) note.content = state.content;
  $('current-title').textContent = noteTitle(state.current.path, state.content);
  setStatus('保存中…');
  wordCount();
  renderList();
  if (state.saveTimer) clearTimeout(state.saveTimer);
  state.saveTimer = setTimeout(() => {
    state.saveTimer = null;
    saveCurrent().catch(() => {});
  }, 350);
  if (state.preview) renderPreview();
}

async function newNote() {
  await saveCurrent();
  const file = unusedNoteFile(`note-${Date.now().toString(36)}.txt`);
  const path = notePath(file);
  const id = allocateNoteId(state.vault);
  const createdAt = Date.now();
  const wasDirty = state.vault.dirty;
  requireOk(native('writeText', path, ''));
  try {
    registerVaultNote(state.vault, { id, file, createdAt });
    persistManifest();
  } catch (err) {
    delete state.vault.records[id];
    state.vault.dirty = wasDirty;
    // 保留未登记正文供下次扫描恢复，不冒然删除可能被并发改写的文件。
    throw err;
  }
  state.notes.push({ id, file, createdAt, path, name: file, mtimeMs: createdAt, size: 0, content: '' });
  await openNote(id);
  editor.focus();
  syncSchedule();
}
async function deleteCurrent() {
  if (!state.current) return;
  const { id, path } = state.current;
  if (!window.confirm(`确定删除「${noteTitle(path, currentContent())}」吗？`)) return;
  await saveCurrent();
  requireOk(native('deleteFile', path));
  const failures = [];
  const oldRecord = state.vault.records[id];
  const wasDirty = state.vault.dirty;
  unregisterVaultNote(state.vault, id);
  if (state.vault.formatVersion === 1) {
    try { persistManifest(); }
    catch (err) {
      state.vault.records[id] = oldRecord;
      state.vault.dirty = wasDirty;
      failures.push(`正文已删除，但清单更新失败：${err.message || err}`);
    }
  }
  const nextPins = new Set(state.pins);
  nextPins.delete(id);
  if (!failures.length && nextPins.size !== state.pins.size) {
    try { persistPins(nextPins); } catch (err) { failures.push(`置顶更新失败：${err.message || err}`); }
  }
  state.pins = nextPins;
  state.notes = state.notes.filter((n) => n.id !== id);
  state.current = null;
  state.content = '';
  state.dirty = false;
  state.config.lastSelectedNoteId = null;
  saveConfig();
  if (!failures.length) syncSchedule();
  editor.value = '';
  $('current-title').textContent = '选择一篇笔记';
  $('current-title').title = '';
  renderList();
  if (state.notes.length) await openNote(sortNotes(state.notes, state.pins)[0].id);
  else $('welcome').hidden = false;
  if (failures.length) throw new Error(failures.join('；'));
}
function togglePin() {
  if (!state.current) return;
  const nextPins = new Set(state.pins);
  if (nextPins.has(state.current.id)) nextPins.delete(state.current.id); else nextPins.add(state.current.id);
  try {
    persistPins(nextPins);
    renderList();
    syncSchedule();
  } catch (err) {
    setStatus(`置顶保存失败：${err.message || err}`, true);
  }
}

function wrapSelection(prefix, suffix = prefix) {
  if (!state.current) return;
  const start = editor.selectionStart;
  const end = editor.selectionEnd;
  const selected = editor.value.slice(start, end);
  editor.setRangeText(prefix + selected + suffix, start, end, 'end');
  editor.focus();
  editor.setSelectionRange(start + prefix.length, start + prefix.length + selected.length);
  scheduleSave();
}
function toggleTask() {
  if (!state.current) return;
  const pos = editor.selectionStart;
  const before = editor.value.slice(0, pos);
  const lineStart = before.lastIndexOf('\n') + 1;
  const lineEndIdx = editor.value.indexOf('\n', pos);
  const lineEnd = lineEndIdx === -1 ? editor.value.length : lineEndIdx;
  const line = editor.value.slice(lineStart, lineEnd);
  let next;
  if (/^\s*- \[[ xX]\]/.test(line)) next = line.replace(/^(\s*- )\[([ xX])\]/, (_, a, b) => a + (b === ' ' ? 'x' : ' '));
  else next = '- [ ] ' + line;
  editor.setRangeText(next, lineStart, lineEnd, 'end');
  editor.focus();
  scheduleSave();
}

function importNote() {
  const id = `pick-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 8)}`;
  pickCallbacks.set(id, (path) => importNoteFromPath(path));
  N.pick('file', id);
}
async function importNoteFromPath(sourcePath) {
  if (!/\.txt$/i.test(baseName(sourcePath))) throw new Error('只支持导入 .txt 笔记');
  await saveCurrent();
  const content = requireOk(native('readText', sourcePath)).content || '';
  const file = unusedNoteFile(baseName(sourcePath));
  const path = notePath(file);
  const id = allocateNoteId(state.vault);
  const wasDirty = state.vault.dirty;
  requireOk(native('writeText', path, content));
  try {
    registerVaultNote(state.vault, { id, file, createdAt: null });
    persistManifest();
  } catch (err) {
    delete state.vault.records[id];
    state.vault.dirty = wasDirty;
    // 保留导入正文供恢复；不能因并发者可能写入相同内容就删除文件。
    throw err;
  }
  state.notes.push({ id, file, createdAt: null, path, name: file, mtimeMs: Date.now(), size: content.length, content });
  await openNote(id);
  syncSchedule();
}
window.__shanjiHapPickResult = (id, raw) => {
  const cb = pickCallbacks.get(id);
  if (!cb) return;
  pickCallbacks.delete(id);
  const result = parse(raw);
  if (result.ok && result.path) {
    Promise.resolve(cb(result.path)).catch((err) => setStatus(`导入失败：${err.message || err}`, true));
  } else if (!result.cancelled) setStatus(result.err || '导入失败', true);
};
window.__shanjiHapOpenIncoming = (path) => importNoteFromPath(path).catch((err) => setStatus(`导入失败：${err.message || err}`, true));

function bindEvents() {
  $('new-note').addEventListener('click', () => newNote().catch((e) => setStatus(e.message, true)));
  $('import-note').addEventListener('click', importNote);
  $('delete-note').addEventListener('click', () => deleteCurrent().catch((e) => setStatus(e.message, true)));
  $('toggle-pin').addEventListener('click', togglePin);
  $('toggle-preview').addEventListener('click', () => { state.preview = !state.preview; applyViewMode(); });
  $('search').addEventListener('input', renderList);
  editor.addEventListener('input', scheduleSave);
  preview.addEventListener('click', (event) => {
    const link = event.target.closest('a[data-external]');
    if (!link) return;
    event.preventDefault();
    const r = native('openExternal', link.getAttribute('href'));
    if (!r.ok) setStatus(r.err || '无法打开链接', true);
  });
  document.querySelectorAll('[data-cmd]').forEach((button) => button.addEventListener('click', () => {
    const cmd = button.dataset.cmd;
    if (cmd === 'bold') wrapSelection('**');
    else if (cmd === 'italic') wrapSelection('__');
    else if (cmd === 'code') wrapSelection('`');
    else if (cmd === 'task') toggleTask();
  }));
  $('toggle-settings').addEventListener('click', () => toggleSettings());
  $('close-settings').addEventListener('click', () => { $('settings').hidden = true; });
  $('sync-status').addEventListener('click', () => toggleSettings(true));
  $('sync-test').addEventListener('click', () => syncTestConnection());
  $('sync-now').addEventListener('click', syncManualRun);
  $('sync-save').addEventListener('click', syncSaveSettings);
  $('theme-select').addEventListener('change', (e) => { state.config.theme = e.target.value; applyConfig(); saveConfig(); });
  $('font-size').addEventListener('input', (e) => { state.config.fontSize = Number(e.target.value); applyConfig(); saveConfig(); });
  $('line-height').addEventListener('input', (e) => { state.config.lineHeight = Number(e.target.value); applyConfig(); saveConfig(); });
  document.addEventListener('keydown', (event) => {
    const mod = event.ctrlKey || event.metaKey;
    if (!mod) return;
    const key = event.key.toLowerCase();
    if (key === 's') { event.preventDefault(); saveCurrent().catch(() => {}); }
    else if (key === 'n') { event.preventDefault(); newNote().catch((e) => setStatus(e.message, true)); }
    else if (key === 'f') { event.preventDefault(); $('search').focus(); $('search').select(); }
    else if (key === 'b') { event.preventDefault(); wrapSelection('**'); }
    else if (key === 'i') { event.preventDefault(); wrapSelection('__'); }
    else if (key === 'e') { event.preventDefault(); wrapSelection('`'); }
    else if (event.shiftKey && key === 'l') { event.preventDefault(); toggleTask(); }
  });
  window.addEventListener('beforeunload', () => {
    if (state.current && state.dirty) saveCurrent().catch(() => {});
  });
}

async function init() {
  try {
    if (!N) throw new Error('未找到 shanjiNative 原生桥接');
    loadConfig();
    applyConfig();
    state.env = native('getEnv');
    if (!state.env.notesDir) throw new Error('原生环境未返回 notesDir');
    state.notesDir = state.env.notesDir;
    bindEvents();
    await refreshNotes();
    const startup = native('takeStartupPath');
    const lastSelected = state.notes.find((note) => note.id === state.config.lastSelectedNoteId);
    if (startup.path) await importNoteFromPath(startup.path);
    else if (lastSelected) await openNote(lastSelected.id);
    else if (state.notes.length) await openNote(sortNotes(state.notes, state.pins)[0].id);
    else await newNote();
    setStatus(`闪记 ${state.env.appVersion || ''} · 本地存储`);
    renderSyncStatus();
    syncStartPolling();
    await syncRunOnce(true);
  } catch (err) {
    $('fatal').hidden = false;
    $('fatal').textContent = `闪记初始化失败：${err.message || err}`;
    console.error(err);
  }
}

// ---------- 服务器同步（鸿蒙端） ----------
// 计划逻辑全在 sync.mjs（纯函数，有测试，和 macOS 端 SyncEngine.swift 是同一张状态矩阵）。这里只做 I/O：
// 读盘算哈希、把远端正文落成 .txt、推。页面不能直接联网（CSP），HTTP 走原生桥的 httpRequest → 回调
// window.__shanjiHapSyncHttp。
// Token 在原生 preferences 里；开关和服务器地址在 localStorage；同步状态在 <notesDir>/.shanji-sync.json。
const SYNC_STATE_FILE = '.shanji-sync.json';
const SYNC_CONFIG_KEY = 'shanji-hap-sync-config-v1';
const TOKEN_RE = /^[0-9a-f]{64}$/;
const SYNC_BACKOFF_MS = [5000, 15000, 60000, 300000];   // 连续失败后的退避，和 macOS 端一致
const SYNC_PAGE_SIZE = 20;                              // /changes 每页条数：响应要整页经原生桥回传，页小一点保险
const sync = { running: false, timer: null, poll: null, summary: '', error: '', syncedAt: 0, failures: 0, lastAt: 0 };

function loadSyncConfig() {
  try {
    const raw = JSON.parse(localStorage.getItem(SYNC_CONFIG_KEY) || '{}');
    return { enabled: !!raw && raw.enabled === true, serverURL: raw && typeof raw.serverURL === 'string' ? raw.serverURL : '' };
  } catch { return { enabled: false, serverURL: '' }; }
}
function saveSyncConfig(cfg) {
  try { localStorage.setItem(SYNC_CONFIG_KEY, JSON.stringify({ enabled: !!cfg.enabled, serverURL: cfg.serverURL || '' })); } catch {}
}
/** 允许不写协议（默认 https）。返回去掉末尾斜杠的地址；不合法返回 null */
function syncBaseUrl(raw) {
  const typed = String(raw || '').trim();
  if (!typed) return null;
  const fixed = (typed.includes('://') ? typed : `https://${typed}`).replace(/\/+$/, '');
  try {
    const u = new URL(fixed);
    return (u.protocol === 'https:' || u.protocol === 'http:') && u.host ? fixed : null;
  } catch { return null; }
}
/** 已保存的 Token（小写）。没有或不合法返回 null */
function syncToken() {
  const r = native('getSyncToken');
  const t = r && r.ok ? String(r.token || '').trim().toLowerCase() : '';
  return TOKEN_RE.test(t) ? t : null;
}
function syncEnabled() {
  // 保存路径上也会调用；原生接口出问题时当作「没开启」，不能让保存失败
  try {
    const cfg = loadSyncConfig();
    return !!(cfg.enabled && syncBaseUrl(cfg.serverURL) && syncToken());
  } catch { return false; }
}

// 页面侧的 http 适配：把 sync.mjs 的请求转给原生桥，用 requestId 对上回调（原生回传的是双重编码的 JSON 串）
const syncHttpPending = new Map();
let syncHttpSeq = 0;
window.__shanjiHapSyncHttp = (requestId, raw) => {
  const p = syncHttpPending.get(requestId);
  if (!p) return;
  syncHttpPending.delete(requestId);
  p(parse(raw, null));
};
function syncHttp(method, url, headers, body) {
  return new Promise((resolve, reject) => {
    const requestId = `r${Date.now().toString(36)}${(syncHttpSeq++).toString(36)}`;
    const token = String(headers.Authorization || '').replace(/^Bearer\s+/i, '');
    // 没有请求体传空串（不传 null：ArkWeb 的 string 参数拿到 JS null 可能被转成 "null"）
    const payload = body === null || body === undefined ? '' : String(body);
    const started = native('httpRequest', requestId, method, url, token, payload);
    if (!started.ok) { reject(new SyncError(started.err || '原生请求没有发起', 'native')); return; }
    const timer = setTimeout(() => {
      if (syncHttpPending.delete(requestId)) reject(new SyncError('请求超时', 'timeout'));
    }, 60000);
    syncHttpPending.set(requestId, (r) => {
      clearTimeout(timer);
      if (!r || r.ok !== true) reject(new SyncError((r && r.err) || '网络请求失败', 'network'));
      else resolve({ status: r.status, text: r.text });
    });
  });
}

function syncStatePath() { return notePath(SYNC_STATE_FILE); }
function loadSyncState() {
  const raw = readOptionalText(syncStatePath());
  const deviceIdKey = 'shanji-hap-sync-device-id';
  let deviceId = localStorage.getItem(deviceIdKey);
  if (!deviceId) {
    deviceId = `hap-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 8)}`;
    try { localStorage.setItem(deviceIdKey, deviceId); } catch {}
  }
  return parseState(raw, deviceId);
}
function saveSyncState(st) { requireOk(native('writeText', syncStatePath(), serializeState(st))); }

/** 扫描本地：每篇正文算哈希。正在编辑且有未保存改动的以磁盘内容算（不是编辑框里的草稿），并记进 unsavedDraftIds */
function syncScan() {
  const files = {}; const hashes = {}; const pins = {}; const unsaved = new Set();
  for (const n of state.notes) {
    files[n.id] = n.file;
    if (n.id === state.current?.id && state.dirty) {
      unsaved.add(n.id);
      hashes[n.id] = contentHash(requireOk(native('readText', n.path)).content || '');
    } else {
      hashes[n.id] = contentHash(n.content || '');
    }
  }
  const st = loadSyncState();
  // .pins.json 不记时间。这里给的值只是「本地有没有置顶」的标记，改动时间由计划器一律取 now
  for (const id of state.pins) pins[id] = st.pins[id]?.updatedAt ?? 0;
  return { snapshot: { files, hashes, pins, unsavedDraftIds: unsaved }, state: st };
}

/** 把远端正文落成一篇 .txt（已存在就覆盖），登记清单。正在编辑且有未保存草稿的不碰 */
function syncWriteLocal(noteId, content, createdAt) {
  const existing = state.vault.records[noteId]?.file || null;
  if (existing && noteId === state.current?.id && state.dirty) {
    throw new SyncError('正在编辑的笔记不能被同步覆盖', 'editing');
  }
  let file = existing;
  const created = createdAt ?? Date.now();
  if (!file) {
    // 先写正文、再登记清单（Vault v1 的顺序）：清单写失败时回滚内存里的记录，正文留给下次扫描接管，
    // 不会留下「清单里有、文件却没有」的悬空记录
    file = unusedNoteFile(fileNameFor(content, noteId) + '.txt');
    requireOk(native('writeText', notePath(file), content));
    const wasDirty = state.vault.dirty;
    registerVaultNote(state.vault, { id: noteId, file, createdAt: created });
    try {
      persistManifest();
    } catch (err) {
      delete state.vault.records[noteId];
      state.vault.dirty = wasDirty;
      throw err;
    }
  } else {
    requireOk(native('writeText', notePath(file), content));
  }
  // 内存里的列表跟上磁盘，不依赖随后的 refreshNotes
  const note = state.notes.find((n) => n.id === noteId);
  if (note) note.content = content;
  else state.notes.push({ id: noteId, file, createdAt: created, path: notePath(file), name: file, mtimeMs: Date.now(), size: content.length, content });
  if (noteId === state.current?.id) {
    // 同一个事件循环里把编辑器切到新正文（上面已确认没有未保存草稿），之后打的字都基于它
    state.current.savedContent = content;
    state.content = content;
    editor.value = content;
    $('current-title').textContent = noteTitle(state.current.path, content);
    wordCount();
    if (state.preview) renderPreview();
  }
  return file;
}
function syncTrashLocal(noteId) {
  const rec = state.vault.records[noteId];
  if (!rec) return;
  if (noteId === state.current?.id && state.dirty) throw new SyncError('正在编辑的笔记不能被同步删除', 'editing');
  requireOk(native('deleteFile', notePath(rec.file)));
  unregisterVaultNote(state.vault, noteId);
  if (state.vault.formatVersion === 1) persistManifest();
  state.notes = state.notes.filter((n) => n.id !== noteId);
  if (noteId === state.current?.id) {
    // 和手动删除一样清掉编辑器；之后由 syncRunOnce 切到列表第一篇
    state.current = null;
    state.content = '';
    state.config.lastSelectedNoteId = null;
    saveConfig();
    editor.value = '';
    $('current-title').textContent = '选择一篇笔记';
    $('current-title').title = '';
  }
}
function syncApplyPins(apply) {
  const next = new Set(state.pins);
  for (const [id, on] of Object.entries(apply)) { if (on) next.add(id); else next.delete(id); }
  persistPins(next);
}

/** 跑一轮。失败不抛，记在 sync.error。force 跳过失败退避（手动 / 切回前台） */
async function syncRunOnce(force = false) {
  if (sync.running || !syncEnabled()) return;
  if (!force && sync.failures > 0) {
    const backoff = SYNC_BACKOFF_MS[Math.min(sync.failures, SYNC_BACKOFF_MS.length) - 1];
    if (Date.now() - sync.lastAt < backoff) return;
  }
  sync.running = true;
  sync.lastAt = Date.now();
  renderSyncStatus();
  try {
    const client = makeClient(syncHttp, { baseUrl: syncBaseUrl(loadSyncConfig().serverURL), token: syncToken(), pageSize: SYNC_PAGE_SIZE });
    const { snapshot, state: st } = syncScan();
    let pulled = await client.changes(st.cursor);
    // 服务端的最大 seq 比本机见过的还小：它从备份恢复过。从头拉一遍完整状态
    if (Number.isSafeInteger(pulled.upper) && pulled.upper < st.maxSeqSeen) {
      const rolledUpper = pulled.upper;
      pulled = await client.changes(0);
      // 下调 maxSeqSeen 到回滚后的新基线：不然之后每 30 秒都会继续判定成「又回滚了」并反复全量重拉
      st.maxSeqSeen = Number.isSafeInteger(pulled.upper) ? pulled.upper : rolledUpper;
      // 重拉结果里没有、本地却记着 rev>0 的笔记，服务端已经没有它们了：把 rev 归零，计划器才会当成新笔记重推。
      // 本地是墓碑的不动（服务端也没有，没什么可删）
      const seen = new Set(pulled.notes.map((n) => n.noteId));
      for (const [id, ns] of Object.entries(st.notes)) {
        if (ns.rev > 0 && !seen.has(id) && !ns.deleted) st.notes[id] = { ...ns, rev: 0 };
      }
    }
    const now = Date.now();
    const plan = computePlan({ snapshot, remoteNotes: pulled.notes, remotePins: pulled.pins, state: st, cursor: pulled.cursor, now });
    // 正在编辑且有未保存草稿的那篇，本轮跳过：不能动它的文件，更不能先写冲突副本——
    // 否则写到一半抛错、状态没存，下一轮会再写一份。它的状态保持原样，等草稿保存后再按冲突处理。
    // 游标也要卡在它的远端变更之前：越过去的话，草稿保存后就再也拉不到那条更新，会被当成「远端没提」直接推
    if (state.current && state.dirty) {
      const id = state.current.id;
      const rn = pulled.notes.find((x) => x.noteId === id);
      const touched = plan.actions[id] || plan.conflicts[id];
      delete plan.actions[id];
      delete plan.conflicts[id];
      plan.notes[id] = st.notes[id];
      if (rn && Number.isSafeInteger(rn.seq)) plan.cursor = Math.min(plan.cursor, Math.max(st.cursor, rn.seq - 1));
      if (touched) plan.summary += '（1 篇正在编辑，稍后处理）';
      plan.writeIds = plan.writeIds.filter((x) => x !== id);
      plan.trashIds = plan.trashIds.filter((x) => x !== id);
      plan.pushIds = plan.pushIds.filter((x) => x !== id);
      plan.conflictIds = plan.conflictIds.filter((x) => x !== id);
    }
    // 1) 冲突：本地版本另存为新笔记（新 noteId，之后推上去）
    const conflictNew = {};
    for (const id of plan.conflictIds) {
      const n = state.notes.find((x) => x.id === id);
      if (!n) continue;
      const copy = conflictContent(requireOk(native('readText', n.path)).content || '');
      const newId = allocateNoteId(state.vault);
      syncWriteLocal(newId, copy, null);
      conflictNew[id] = newId;
      plan.notes[newId] = { rev: 0, sha256: contentHash(copy), deleted: false, updatedAt: now };
    }
    // 2) 远端正文
    for (const id of plan.writeIds) { const a = plan.actions[id]; syncWriteLocal(id, a.content, a.createdAt); }
    // 3) 远端删除
    for (const id of plan.trashIds) syncTrashLocal(id);
    // 4) 置顶（远端赢了的部分）
    if (Object.keys(plan.applyPins).length) syncApplyPins(plan.applyPins);
    // 远端已应用的部分先落盘再推。待推的本地删除 / 置顶此刻还没进状态（计划器不改），
    // 所以推送失败的话下一轮仍会把它们当成待推项重试
    const st2 = { ...st, notes: plan.notes, pins: plan.pins, cursor: plan.cursor };
    if (Number.isSafeInteger(pulled.upper)) st2.maxSeqSeen = Math.max(st.maxSeqSeen, pulled.upper);
    saveSyncState(st2);
    // 5) 推
    const pushNotes = [];
    const addPush = (id, ns) => {
      // 墓碑不依赖本地文件：删掉的笔记已经不在 state.notes 里了
      if (ns.deleted) {
        pushNotes.push({ noteId: id, baseRev: ns.rev, content: '', createdAt: null, updatedAt: ns.updatedAt, deleted: true });
        return;
      }
      const n = state.notes.find((x) => x.id === id);
      if (!n) return;
      const text = requireOk(native('readText', n.path)).content || '';
      // 和 macOS 端一致：超过单篇上限的不推
      if (new TextEncoder().encode(text).length > SYNC_PROTOCOL.maxContentBytes) return;
      pushNotes.push({ noteId: id, baseRev: ns.rev, content: text, createdAt: n.createdAt ?? null, updatedAt: now, deleted: false });
    };
    // 本地删除：计划器没把状态改成墓碑（要等 applied），所以这里按「未删除 + 原 rev」构造，删除标记由动作决定
    for (const id of plan.pushIds) {
      const ns = plan.notes[id] || st2.notes[id] || { rev: 0, updatedAt: now, deleted: false };
      if (plan.actions[id]?.type === 'pushDelete') {
        pushNotes.push({ noteId: id, baseRev: ns.rev, content: '', createdAt: null, updatedAt: now, deleted: true });
      } else {
        addPush(id, ns);
      }
    }
    for (const newId of Object.values(conflictNew)) addPush(newId, plan.notes[newId]);
    let pushed = 0;
    const rejected = [];
    if (pushNotes.length || plan.pushPins.length) {
      const resp = await client.push({ deviceId: st2.deviceId, notes: pushNotes.slice(0, SYNC_PROTOCOL.maxBatch), pins: plan.pushPins.slice(0, SYNC_PROTOCOL.maxBatch) });
      for (const r of resp.notes || []) {
        const sent = pushNotes.find((x) => x.noteId === r.noteId);
        if (!sent) continue;
        if (r.status === 'applied' && r.rev !== undefined && r.rev !== null) {
          st2.notes[r.noteId] = { rev: r.rev, sha256: sent.deleted ? '' : contentHash(sent.content), deleted: sent.deleted, updatedAt: sent.updatedAt };
          // 自己推上去的变更不会出现在自己的拉取里，maxSeqSeen 只能从这里跟上
          if (Number.isSafeInteger(r.seq)) st2.maxSeqSeen = Math.max(st2.maxSeqSeen, r.seq);
          pushed++;
        } else if (r.status === 'conflict' && (r.serverNote === undefined || r.serverNote === null)) {
          // 服务端根本没有这篇（它从备份恢复过）：rev 归零，下一轮当新笔记重推。
          // 不归零的话每次都带着 baseRev>0 被拒，这篇永远同步不上去
          if (st2.notes[r.noteId]) st2.notes[r.noteId] = { ...st2.notes[r.noteId], rev: 0 };
        }
        // 其余 conflict：服务端有了更新的版本，下一轮拉下来走冲突副本
        if (r.status === 'error' && r.message) rejected.push(`${r.noteId}：${r.message}`);
      }
      for (const r of resp.pins || []) {
        const sent = plan.pushPins.find((x) => x.noteId === r.noteId);
        if (r.status === 'applied') {
          if (sent) {
            st2.pins[r.noteId] = { pinned: sent.pinned, updatedAt: sent.updatedAt };
            if (Number.isSafeInteger(r.seq)) st2.maxSeqSeen = Math.max(st2.maxSeqSeen, r.seq);
            pushed++;
          }
        } else if (r.message) rejected.push(`${r.noteId}：${r.message}`);
      }
      saveSyncState(st2);
    }
    sync.summary = plan.summary + (pushed ? `（已推 ${pushed} 项）` : '');
    sync.error = '';
    sync.failures = 0;
    if (plan.summary !== '已是最新') {
      sync.syncedAt = now;
      setStatus(`已同步 · ${sync.summary} ${nowTime(now)}`);
    }
    // 让页面跟上磁盘上的变化。只有本地文件真的动了才重读整个库：30 秒轮询不能白读一遍
    const touched = plan.writeIds.length || plan.trashIds.length || plan.conflictIds.length || Object.keys(plan.applyPins).length;
    if (touched) {
      await refreshNotes();
      if (!state.current && state.notes.length) await openNote(sortNotes(state.notes, state.pins)[0].id);
      else if (!state.notes.length) $('welcome').hidden = false;
    }
    renderList();
  } catch (err) {
    sync.failures++;
    sync.error = err.message || String(err);
    console.error('sync failed', err);
  } finally {
    sync.running = false;
    renderSyncStatus();
  }
}

/** 本地保存 / 删除 / 置顶之后：防抖 2 秒再推（和 macOS 端一致） */
function syncSchedule(delay = 2000) {
  if (!syncEnabled()) return;
  clearTimeout(sync.timer);
  sync.timer = setTimeout(() => { sync.timer = null; syncRunOnce(); }, delay);
}
function syncStop() {
  clearTimeout(sync.timer); sync.timer = null;
  clearInterval(sync.poll); sync.poll = null;
}
/** 前台每 30 秒轻量拉一次 */
function syncStartPolling() {
  syncStop();
  if (!syncEnabled()) return;
  sync.poll = setInterval(() => syncRunOnce(), 30000);
}
// 原生 EntryAbility.onForeground → notifyWebForeground() 调到这里
window.__shanjiHapForeground = () => syncRunOnce(true);

function renderSyncStatus() {
  const el = $('sync-status');
  const cfg = loadSyncConfig();
  el.hidden = !cfg.enabled;
  if (!cfg.enabled) return;
  let text; let title = ''; let error = false;
  if (sync.running) text = '↻ 同步中…';
  else if (sync.error) { text = '↻ 同步失败'; title = sync.error; error = true; }
  else if (!syncEnabled()) { text = '↻ 同步未配置'; title = '点这里填写服务器地址和 Token'; }
  else if (sync.syncedAt) { text = `↻ 已同步 ${nowTime(sync.syncedAt)}`; title = sync.summary; }
  else text = '↻ 未同步';
  el.textContent = text; el.title = title; el.classList.toggle('error', error);
}

// ---------- 设置界面 ----------
function toggleSettings(open = false) {
  const panel = $('settings');
  panel.hidden = open ? false : !panel.hidden;
  if (!panel.hidden) renderSyncSettings();
}
function renderSyncSettings() {
  const cfg = loadSyncConfig();
  $('sync-enabled').checked = !!cfg.enabled;
  $('sync-url').value = cfg.serverURL || '';
  $('sync-token').value = '';
  $('sync-token').placeholder = syncToken() ? '已保存（留空保持不变）' : '在服务器上 openssl rand -hex 32 生成';
  syncMessage(sync.error, !!sync.error);
}
function syncMessage(text, error = false) {
  const el = $('sync-message');
  el.textContent = text || '';
  el.classList.toggle('error', !!error);
}
async function syncTestConnection() {
  const url = syncBaseUrl($('sync-url').value);
  const token = String($('sync-token').value || '').trim().toLowerCase() || syncToken() || '';
  if (!url) return syncMessage('服务器地址格式不对', true);
  if (!TOKEN_RE.test(token)) return syncMessage('Token 应该是 64 位十六进制（openssl rand -hex 32）', true);
  $('sync-test').disabled = true;
  syncMessage('测试中…');
  try {
    const h = await makeClient(syncHttp, { baseUrl: url, token }).health();
    syncMessage(h && h.ok ? `连接正常 · 服务器上 ${h.noteCount} 篇` : '服务器返回异常', !(h && h.ok));
  } catch (err) {
    syncMessage(err.message || String(err), true);
  } finally {
    $('sync-test').disabled = false;
  }
}
async function syncManualRun() {
  syncMessage(sync.running ? '正在同步…' : '同步中…');
  await syncRunOnce(true);
  syncMessage(sync.error || sync.summary || '已是最新', !!sync.error);
}
async function syncSaveSettings() {
  const enabled = $('sync-enabled').checked;
  const serverURL = String($('sync-url').value || '').trim();
  const token = String($('sync-token').value || '').trim().toLowerCase();
  if (enabled && !syncBaseUrl(serverURL)) return syncMessage('服务器地址格式不对', true);
  if (token && !TOKEN_RE.test(token)) return syncMessage('Token 应该是 64 位十六进制（openssl rand -hex 32）', true);
  if (token) {
    const r = native('setSyncToken', token);
    if (!r.ok) return syncMessage(`Token 保存失败：${r.err || ''}`, true);
  }
  saveSyncConfig({ enabled, serverURL });
  syncStop();
  sync.error = ''; sync.failures = 0; sync.summary = ''; sync.syncedAt = 0;
  renderSyncStatus();
  if (!syncEnabled()) {
    return syncMessage(enabled ? '已保存，但还缺服务器地址或 Token，同步没有开启' : '已保存，同步已关闭');
  }
  syncStartPolling();
  syncMessage('已保存，正在同步…');
  await syncRunOnce(true);
  syncMessage(sync.error || sync.summary || '已是最新', !!sync.error);
}

init();
