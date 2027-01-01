// Shanji Vault v0/v1 的纯逻辑。无 DOM、网络或原生文件依赖，便于两端共享 golden fixtures。
// 文件 I/O 由调用方完成；正文必须先于清单原子写入，本模块只描述变更，不直接写盘。

export const MANIFEST_FILE = '.shanji.json';
export const PINS_FILE = '.pins.json';

const ULID_ALPHABET = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

export class VaultFormatError extends Error {
  constructor(message, code = 'invalid-manifest') {
    super(message);
    this.name = 'VaultFormatError';
    this.code = code;
  }
}

export function isValidNoteId(value) {
  if (typeof value !== 'string') return false;
  const length = [...value].length;
  return length >= 1 && length <= 128 && value !== '.' && value !== '..' && !/[/\\\0]/.test(value);
}

export function isValidNoteFile(value, extensions = ['md', 'txt']) {
  if (typeof value !== 'string') return false;
  const length = [...value].length;
  if (length < 4 || length > 255 || /[/\\\0]/.test(value) || value === '.' || value === '..') return false;
  return extensions.some((ext) => value.endsWith(`.${ext}`));
}

export function noteStem(file) {
  return String(file || '').replace(/\.(?:md|txt)$/i, '');
}

export function normalizeCreatedAt(value) {
  return Number.isSafeInteger(value) && value >= 0 ? value : null;
}

/** 生成 26 字符 Crockford Base32 ULID；可注入时间和随机源以便测试。 */
export function generateNoteId(now = Date.now(), random = Math.random) {
  let time = Math.max(0, Math.min(2 ** 48 - 1, Math.floor(now)));
  let id = '';
  for (let i = 0; i < 10; i += 1) {
    id = ULID_ALPHABET[time % 32] + id;
    time = Math.floor(time / 32);
  }
  for (let i = 0; i < 16; i += 1) {
    const value = Number(random());
    const index = Number.isFinite(value) ? Math.max(0, Math.min(31, Math.floor(value * 32))) : 0;
    id += ULID_ALPHABET[index];
  }
  return id;
}

function parseManifest(raw) {
  if (raw === null || raw === undefined) return { version: 0, root: { schemaVersion: 1, notes: {} } };
  let root = raw;
  if (typeof raw === 'string') {
    try { root = JSON.parse(raw); } catch {
      throw new VaultFormatError('清单不是有效 JSON，未按 v0 覆盖');
    }
  }
  if (!root || typeof root !== 'object' || Array.isArray(root)) {
    throw new VaultFormatError('清单根节点无效，未按 v0 覆盖');
  }
  if (root.schemaVersion !== 1) {
    const code = Number.isInteger(root.schemaVersion) && root.schemaVersion > 1
      ? 'unsupported-version' : 'invalid-manifest';
    throw new VaultFormatError(code === 'unsupported-version' ? '清单版本较新，请升级闪记' : '清单 schemaVersion 无效', code);
  }
  if (!root.notes || typeof root.notes !== 'object' || Array.isArray(root.notes)) {
    throw new VaultFormatError('清单 notes 无效，未按 v0 覆盖');
  }
  return { version: 1, root };
}

/**
 * 扩展名分大小写，和 isValidNoteFile、manifest schema、macOS 的 VaultFormat 一致（规范：v1 写出仅小写 .md/.txt）。
 * 以前这里不分大小写：NOTE.TXT 会被扫成笔记，序列化清单时却被拒 → 整个库的清单写不出来，任何一篇都存不了。
 * 大写扩展名的文件不加载、不改名（规范：不批量改名），和它在 macOS 上的处境相同
 */
function extensionAllowed(file, extensions) {
  const name = String(file || '');
  return extensions.some((ext) => name.endsWith(`.${ext}`));
}

/**
 * 从目录条目和可选清单建立内存视图。
 * entries 使用原生 listDir 的形状；manifestText 为 null/undefined 表示 v0。
 * 清单记录可含 .md/.txt；extensions 仅限制当前平台自动加载哪些正文，HAP 传 ['txt']。
 */
export function resolveVault({ entries = [], manifestText = null, extensions = ['md', 'txt'], createId = generateNoteId } = {}) {
  const { version, root } = parseManifest(manifestText);
  const disk = new Map();
  for (const entry of entries) {
    if (!entry || entry.isFile !== true || typeof entry.name !== 'string') continue;
    if (!extensionAllowed(entry.name, extensions)) continue;
    if (!disk.has(entry.name)) disk.set(entry.name, entry);
  }

  const records = {};
  const notes = [];
  const claimedFiles = new Set();
  const rawNotes = version === 1 ? root.notes : {};

  // 保留合法记录（包括另一平台的正文和暂时缺失的文件），但不能让两个 ID 指向同一个正文。
  for (const id of Object.keys(rawNotes).sort()) {
    const candidate = rawNotes[id];
    if (!isValidNoteId(id) || !candidate || typeof candidate !== 'object' || Array.isArray(candidate)
        || !isValidNoteFile(candidate.file, ['md', 'txt']) || claimedFiles.has(candidate.file)) continue;
    const record = { ...candidate, file: candidate.file, createdAt: normalizeCreatedAt(candidate.createdAt) };
    records[id] = record;
    claimedFiles.add(candidate.file);
    const entry = disk.get(candidate.file);
    if (entry && extensionAllowed(candidate.file, extensions)) {
      notes.push({ id, file: candidate.file, createdAt: record.createdAt, entry });
    }
  }

  let dirty = version === 0;
  const allocate = () => {
    for (let attempt = 0; attempt < 128; attempt += 1) {
      const id = createId();
      if (isValidNoteId(id) && !records[id]) return id;
    }
    throw new VaultFormatError('无法分配不冲突的 noteId', 'id-conflict');
  };

  // 扫描未登记正文：不删除、不改名。优先沿用 stem；冲突时分配新 ID，绝不覆盖已有记录。
  for (const file of [...disk.keys()].sort()) {
    if (claimedFiles.has(file)) continue;
    const legacyId = noteStem(file);
    const id = isValidNoteId(legacyId) && !records[legacyId] ? legacyId : allocate();
    const record = { file, createdAt: null };
    records[id] = record;
    claimedFiles.add(file);
    notes.push({ id, file, createdAt: null, entry: disk.get(file) });
    dirty = true;
  }

  notes.sort((a, b) => a.id < b.id ? -1 : (a.id > b.id ? 1 : 0));
  return { formatVersion: version, root: { ...root }, records, notes, dirty };
}

export function allocateNoteId(vault, createId = generateNoteId) {
  for (let attempt = 0; attempt < 128; attempt += 1) {
    const id = createId();
    if (isValidNoteId(id) && !vault.records[id]) return id;
  }
  throw new VaultFormatError('无法分配不冲突的 noteId', 'id-conflict');
}

export function registerVaultNote(vault, { id, file, createdAt = Date.now(), metadata = {} }) {
  if (!isValidNoteId(id)) throw new VaultFormatError('noteId 无效', 'invalid-id');
  if (!isValidNoteFile(file, ['md', 'txt'])) throw new VaultFormatError('笔记文件名无效', 'invalid-file');
  if (vault.records[id] && vault.records[id].file !== file) {
    throw new VaultFormatError('noteId 已用于另一篇笔记', 'id-conflict');
  }
  if (Object.entries(vault.records).some(([otherId, record]) => otherId !== id && record.file === file)) {
    throw new VaultFormatError('文件名已用于另一篇笔记', 'file-conflict');
  }
  vault.records[id] = { ...metadata, file, createdAt: normalizeCreatedAt(createdAt) };
  vault.dirty = true;
  return vault.records[id];
}

/** 应用内重命名只改 file；noteId 和历史目录键保持不动。 */
export function renameVaultNote(vault, id, file) {
  if (!vault.records[id]) throw new VaultFormatError('笔记不存在', 'missing-note');
  if (!isValidNoteFile(file, ['md', 'txt'])) throw new VaultFormatError('笔记文件名无效', 'invalid-file');
  if (Object.entries(vault.records).some(([otherId, record]) => otherId !== id && record.file === file)) {
    throw new VaultFormatError('目标文件已属于另一篇笔记', 'file-conflict');
  }
  vault.records[id] = { ...vault.records[id], file };
  vault.dirty = true;
}

export function unregisterVaultNote(vault, id) {
  if (vault.records[id]) {
    delete vault.records[id];
    vault.dirty = true;
  }
}

export function serializeManifest(vault) {
  const notes = {};
  for (const id of Object.keys(vault.records).sort()) {
    const record = vault.records[id];
    if (!isValidNoteId(id) || !isValidNoteFile(record.file, ['md', 'txt'])) {
      throw new VaultFormatError('内存中的清单记录无效，拒绝写盘');
    }
    notes[id] = { ...record, file: record.file, createdAt: normalizeCreatedAt(record.createdAt) };
  }
  const root = { ...vault.root, schemaVersion: 1, notes };
  return `${JSON.stringify(root, null, 2)}\n`;
}

export function markManifestSaved(vault) {
  vault.formatVersion = 1;
  vault.root = { ...vault.root, schemaVersion: 1, notes: vault.records };
  vault.dirty = false;
}

function normalizeAbsolutePath(path) {
  const out = [];
  for (const part of String(path || '').replace(/\\/g, '/').split('/')) {
    if (!part || part === '.') continue;
    if (part === '..') out.pop();
    else out.push(part);
  }
  return '/' + out.join('/');
}

function pinValues(raw) {
  if (raw instanceof Set) return [...raw];
  if (Array.isArray(raw)) return raw;
  if (typeof raw !== 'string' || !raw.trim()) return [];
  try {
    const parsed = JSON.parse(raw);
    return Array.isArray(parsed) ? parsed : [];
  } catch {
    return [];
  }
}

/**
 * 将 HAP 旧 absolute-path 置顶和已有 noteId 安全合并；库外路径、子目录和非法 ID 均丢弃。
 * notes 是当前平台加载的正文（只用来把旧绝对路径换算成 noteId）；
 * records 是完整清单（含另一平台的正文）。已有的 noteId 只要还在清单里就保留：
 * 只按 notes 判断的话，HAP 只加载 .txt，共享库里 macOS 笔记的置顶会被滤掉，再写盘就永久丢失
 */
export function migrateLegacyPins(raw, notes, notesDir, records = null) {
  const byId = new Map(notes.map((note) => [note.id, note]));
  const byFile = new Map(notes.map((note) => [note.file, note]));
  const known = records ? new Set(Object.keys(records)) : null;
  const root = normalizeAbsolutePath(notesDir).replace(/\/+$/, '');
  const prefix = root === '/' ? '/' : `${root}/`;
  const result = new Set();
  for (const value of pinValues(raw)) {
    if (typeof value !== 'string') continue;
    if (byId.has(value)) {
      result.add(value);
      continue;
    }
    // 清单里登记着、但当前平台没加载的正文（另一平台的笔记）：置顶照常保留
    if (known && known.has(value)) {
      if (isValidNoteId(value)) result.add(value);
      continue;
    }
    if (!value.startsWith('/')) continue;
    const candidate = normalizeAbsolutePath(value);
    if (!candidate.startsWith(prefix)) continue;
    const file = candidate.slice(prefix.length);
    if (!file || file.includes('/') || file.includes('\\')) continue;
    const note = byFile.get(file);
    if (note) result.add(note.id);
  }
  return [...result].sort();
}

/**
 * records 给了就按完整清单（含另一平台的正文）判断 ID 是否有效；不给则沿用 notes（当前平台加载的正文）。
 * 只按 notes 过滤会丢掉 macOS 笔记的置顶，见 migrateLegacyPins
 */
export function serializePins(pins, notes = null, records = null) {
  const existing = records ? new Set(Object.keys(records))
    : notes ? new Set(notes.map((note) => note.id)) : null;
  const values = [...new Set(pinValues(pins).filter((id) => isValidNoteId(id) && (!existing || existing.has(id))))].sort();
  return `${JSON.stringify(values, null, 2)}\n`;
}