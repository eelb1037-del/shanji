import {
  baseName, noteTitle, noteSnippet, noteMatches, sortNotes, markdownToHtml,
} from './core.mjs';
import {
  MANIFEST_FILE, PINS_FILE, resolveVault, serializeManifest, markManifestSaved,
  allocateNoteId, registerVaultNote, unregisterVaultNote, migrateLegacyPins, serializePins,
} from './vault.mjs';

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
function nowTime() {
  const d = new Date();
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
  $('toggle-settings').addEventListener('click', () => { $('settings').hidden = !$('settings').hidden; });
  $('close-settings').addEventListener('click', () => { $('settings').hidden = true; });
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
  } catch (err) {
    $('fatal').hidden = false;
    $('fatal').textContent = `闪记初始化失败：${err.message || err}`;
    console.error(err);
  }
}

init();
