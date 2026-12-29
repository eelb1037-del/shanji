import {
  baseName, noteTitle, noteSnippet, noteMatches, sortNotes, markdownToHtml,
} from './core.mjs';

const N = window.shanjiNative;
const $ = (id) => document.getElementById(id);
const editor = $('editor');
const preview = $('preview');
const state = {
  env: null,
  notesDir: '',
  notes: [],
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
  try { state.pins = new Set(JSON.parse(localStorage.getItem(PINS_KEY) || '[]')); } catch { state.pins = new Set(); }
}
function saveConfig() {
  try {
    localStorage.setItem(CONFIG_KEY, JSON.stringify(state.config));
    localStorage.setItem(PINS_KEY, JSON.stringify([...state.pins]));
  } catch {}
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
    item.className = 'note-item' + (state.current?.path === note.path ? ' active' : '');
    item.addEventListener('click', () => openNote(note.path));

    const title = document.createElement('div');
    title.className = 'note-title';
    if (state.pins.has(note.path)) {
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
  const pinned = state.current && state.pins.has(state.current.path);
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
  if (!entries.some((e) => e.isFile && /\.(md|markdown|mdown|mkd|mdx)$/i.test(e.name))) {
    requireOk(native('ensureSample'));
    result = requireOk(native('listDir', state.notesDir));
    entries = result.entries || [];
  }
  const notes = [];
  for (const entry of entries) {
    if (!entry.isFile || !/\.(md|markdown|mdown|mkd|mdx)$/i.test(entry.name)) continue;
    const path = state.notesDir.replace(/\/+$/, '') + '/' + entry.name;
    const old = state.notes.find((n) => n.path === path);
    let content = old?.content || '';
    if (!(state.current?.path === path && state.dirty)) {
      const read = native('readText', path);
      if (read.ok) content = read.content || '';
    }
    notes.push({ path, name: entry.name, mtimeMs: entry.mtimeMs || 0, size: entry.size || 0, content });
  }
  state.notes = notes;
  renderList();
}

async function openNote(path) {
  if (!path) return;
  await saveCurrent();
  const read = native('readText', path);
  requireOk(read);
  state.current = { path };
  state.content = read.content || '';
  editor.value = state.content;
  state.dirty = false;
  if (!state.notes.some((n) => n.path === path)) {
    const st = native('stat', path);
    state.notes.push({ path, name: baseName(path), mtimeMs: st.mtimeMs || Date.now(), size: st.size || 0, content: state.content });
  }
  $('welcome').hidden = true;
  $('current-title').textContent = noteTitle(path, state.content);
  $('file-path').textContent = path;
  renderList();
  applyViewMode();
  wordCount();
}

async function saveCurrent() {
  if (!state.current || !state.dirty) return;
  const path = state.current.path;
  const content = currentContent();
  const seq = ++state.saveSeq;
  setStatus('保存中…');
  try {
    requireOk(native('writeText', path, content));
    if (seq !== state.saveSeq || state.current?.path !== path) return;
    state.content = content;
    state.dirty = false;
    const note = state.notes.find((n) => n.path === path);
    if (note) { note.content = content; note.mtimeMs = Date.now(); note.size = content.length; }
    setStatus(`已保存 ${nowTime()}`);
    renderList();
  } catch (err) {
    setStatus(`保存失败：${err.message || err}`, true);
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
  const path = `${state.notesDir}/note-${Date.now().toString(36)}.md`;
  requireOk(native('writeText', path, ''));
  state.notes.push({ path, name: baseName(path), mtimeMs: Date.now(), size: 0, content: '' });
  await openNote(path);
  editor.focus();
}
async function deleteCurrent() {
  if (!state.current) return;
  const path = state.current.path;
  if (!window.confirm(`确定删除「${noteTitle(path, currentContent())}」吗？`)) return;
  await saveCurrent();
  requireOk(native('deleteFile', path));
  state.pins.delete(path);
  saveConfig();
  state.notes = state.notes.filter((n) => n.path !== path);
  state.current = null;
  state.content = '';
  state.dirty = false;
  editor.value = '';
  $('current-title').textContent = '选择一篇笔记';
  $('file-path').textContent = '';
  renderList();
  if (state.notes.length) await openNote(sortNotes(state.notes, state.pins)[0].path);
  else $('welcome').hidden = false;
}
function togglePin() {
  if (!state.current) return;
  const path = state.current.path;
  if (state.pins.has(path)) state.pins.delete(path); else state.pins.add(path);
  saveConfig();
  renderList();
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
  pickCallbacks.set(id, (path) => openNote(path));
  N.pick('file', id);
}
window.__shanjiHapPickResult = (id, raw) => {
  const cb = pickCallbacks.get(id);
  if (!cb) return;
  pickCallbacks.delete(id);
  const result = parse(raw);
  if (result.ok && result.path) cb(result.path);
  else if (!result.cancelled) setStatus(result.err || '导入失败', true);
};
window.__shanjiHapOpenIncoming = (path) => openNote(path);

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
    if (state.current && state.dirty) {
      try { requireOk(native('writeText', state.current.path, currentContent())); } catch {}
    }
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
    if (startup.path) await openNote(startup.path);
    else if (state.notes.length) await openNote(sortNotes(state.notes, state.pins)[0].path);
    else await newNote();
    setStatus(`闪记 ${state.env.appVersion || ''} · 本地存储`);
  } catch (err) {
    $('fatal').hidden = false;
    $('fatal').textContent = `闪记初始化失败：${err.message || err}`;
    console.error(err);
  }
}

init();
