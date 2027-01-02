// 闪记跨端同步（鸿蒙端纯逻辑）：与 sync-server/ 的协议对接。
//
// 不碰 DOM、不碰 ArkTS：I/O 全部通过参数注入，所以能直接被 npm run test:harmony 跑。
// 状态矩阵必须和 macOS 端的 SyncEngine.swift (SyncPlanner.compute) 逐格一致——两端对「什么算冲突」
// 的判定不同的话，同一篇笔记会在两端各生成一份冲突副本。
//
// 安全边界：Token 不进笔记目录、不进 localStorage 的明文配置；由原生层加密保存。
// 同步状态存在 <notesDir>/.shanji-sync.json。

// ---------- 零依赖 SHA-256（FIPS 180-4），Node 和 WebView 都能跑 ----------
// 生成 SHA-256 碰撞或随机 ID 不需要 CSPRNG，但浏览器 crypto.subtle 在 file:// / rawfile 下不一定可用，所以手写一份。
const K = [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];
const W = new Int32Array(64);
const H0 = new Int32Array([0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]);

function utf8Bytes(text) {
  // TextEncoder 在 WebView / Node 都有；没有就手写
  if (typeof TextEncoder !== 'undefined') return new TextEncoder().encode(text);
  const out = [];
  for (const ch of text) {
    const cp = ch.codePointAt(0);
    if (cp < 0x80) out.push(cp);
    else if (cp < 0x800) out.push(0xc0 | (cp >> 6), 0x80 | (cp & 63));
    else if (cp < 0x10000) out.push(0xe0 | (cp >> 12), 0x80 | ((cp >> 6) & 63), 0x80 | (cp & 63));
    else out.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 63), 0x80 | ((cp >> 6) & 63), 0x80 | (cp & 63));
  }
  return new Uint8Array(out);
}

export function sha256(text) {
  const bytes = utf8Bytes(text);
  const bitLen = bytes.length * 8;
  const padded = new Uint8Array(((bytes.length + 9 + 63) >> 6) << 6);
  padded.set(bytes);
  padded[bytes.length] = 0x80;
  const dv = new DataView(padded.buffer);
  dv.setUint32(padded.length - 8, Math.floor(bitLen / 0x100000000));
  dv.setUint32(padded.length - 4, bitLen >>> 0);
  const h = new Int32Array(H0);
  const rotr = (x, n) => (x >>> n) | (x << (32 - n));
  for (let off = 0; off < padded.length; off += 64) {
    for (let i = 0; i < 16; i++) W[i] = dv.getUint32(off + i * 4);
    for (let i = 16; i < 64; i++) {
      const s0 = rotr(W[i - 15], 7) ^ rotr(W[i - 15], 18) ^ (W[i - 15] >>> 3);
      const s1 = rotr(W[i - 2], 17) ^ rotr(W[i - 2], 19) ^ (W[i - 2] >>> 10);
      W[i] = (W[i - 16] + s0 + W[i - 7] + s1) | 0;
    }
    let [a, b, c, d, e, f, g, hh] = h;
    for (let i = 0; i < 64; i++) {
      const S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      const ch = (e & f) ^ (~e & g);
      const t1 = (hh + S1 + ch + K[i] + W[i]) | 0;
      const S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      const maj = (a & b) ^ (a & c) ^ (b & c);
      const t2 = (S0 + maj) | 0;
      hh = g; g = f; f = e; e = (d + t1) | 0; d = c; c = b; b = a; a = (t1 + t2) | 0;
    }
    h[0] = (h[0] + a) | 0; h[1] = (h[1] + b) | 0; h[2] = (h[2] + c) | 0; h[3] = (h[3] + d) | 0;
    h[4] = (h[4] + e) | 0; h[5] = (h[5] + f) | 0; h[6] = (h[6] + g) | 0; h[7] = (h[7] + hh) | 0;
  }
  let hex = '';
  for (const v of h) hex += (v >>> 0).toString(16).padStart(8, '0');
  return hex;
}

/** 正文先归一成 LF 再算哈希，和服务端、macOS 端一致 */
export function contentHash(text) {
  return sha256(String(text).replace(/\r\n?/g, '\n'));
}

// ---------- 协议常量 ----------
export const SYNC_PROTOCOL = Object.freeze({ version: 1, maxContentBytes: 512 * 1024, maxBatch: 500 });

// ---------- 本地同步状态（<notesDir>/.shanji-sync.json） ----------
export function initialState(deviceId) {
  return { schemaVersion: 1, deviceId, cursor: 0, maxSeqSeen: 0, notes: {}, pins: {} };
}

export function parseState(raw, deviceId) {
  if (!raw) return initialState(deviceId);
  let s;
  try { s = JSON.parse(raw); } catch { throw new SyncError(`同步状态文件不是合法 JSON`, 'corrupt-state'); }
  if (!s || typeof s !== 'object' || s.schemaVersion !== 1) throw new SyncError(`同步状态文件版本不支持`, 'corrupt-state');
  // 老状态文件没有 maxSeqSeen：拿 cursor 兜底
  return {
    schemaVersion: 1, deviceId: s.deviceId || deviceId, cursor: Number(s.cursor) || 0,
    maxSeqSeen: Number(s.maxSeqSeen) || Number(s.cursor) || 0,
    notes: s.notes || {}, pins: s.pins || {},
  };
}

export function serializeState(state) {
  return JSON.stringify(state, null, 2) + '\n';
}

export class SyncError extends Error {
  constructor(message, code = 'sync') {
    super(message);
    this.name = 'SyncError';
    this.code = code;
  }
}

// ---------- 文件名 / 冲突副本（和 macOS 端 SyncPlanner.fileName / conflictContent 一致） ----------
export function fileNameFor(content, fallback) {
  let stem = String(content).split('\n')[0].trim();
  if (!stem) stem = fallback;
  stem = stem.replace(/[/\\:*?"<>|#\n\r\t]/g, '-');
  stem = stem.replace(/(?:\s+#[\p{L}\p{N}_-]{1,32})+\s*$/u, '');
  stem = stem.trim();
  if (!stem || stem === '.' || stem === '..') stem = fallback;
  return [...stem].slice(0, 80).join('');
}

export const CONFLICT_SUFFIX = '（冲突副本）';

export function conflictContent(local) {
  const lines = String(local).split('\n');
  if (!lines.length) return CONFLICT_SUFFIX + '\n';
  lines[0] += CONFLICT_SUFFIX;
  return lines.join('\n');
}

// ---------- 同步计划：状态矩阵，和 SyncEngine.swift 的 SyncPlanner.compute 逐格一致 ----------
/**
 * @param {object} p
 * @param {object} p.snapshot  { files: {id→file}, hashes: {id→sha256}, pins: {id→ms}, unsavedDraftIds: Set<string> }
 * @param {Array}  p.remoteNotes
 * @param {Array}  p.remotePins
 * @param {object} p.state     旧状态
 * @param {number} p.cursor    本轮拉到的游标
 * @param {number} p.now       毫秒
 */
export function computePlan({ snapshot, remoteNotes = [], remotePins = [], state, cursor, now }) {
  const actions = {};
  const conflicts = {};
  const applyPins = {};
  const pushPins = [];
  const notes = { ...state.notes };
  const pins = { ...state.pins };
  const remoteById = {};
  for (const n of remoteNotes) remoteById[n.noteId] = n;
  const allIds = new Set([...Object.keys(snapshot.hashes), ...Object.keys(notes), ...Object.keys(remoteById), ...Object.keys(state.pins)]);

  for (const noteId of [...allIds].sort()) {
    const st = notes[noteId] || { rev: 0, sha256: '', deleted: false, updatedAt: 0 };
    const localHash = snapshot.hashes[noteId];
    const exists = localHash !== undefined;
    const localChanged = exists && (st.rev === 0 || st.sha256 !== localHash || st.deleted);
    const localDeleted = !exists && st.rev > 0 && !st.deleted;
    // 远端这条不比我上次确认的新（rev ≤ st.rev）：多半是本机上一轮推上去的回声，也可能是更旧的版本。
    // 当作「远端没提」——否则本机连改两次，第二次就会被自己的回声判成冲突
    const rnRaw = remoteById[noteId];
    const rn = rnRaw && !(st.rev > 0 && rnRaw.rev <= st.rev) ? rnRaw : undefined;
    const remoteHash = rn ? contentHash(rn.content) : undefined;

    let action = null;
    let next = st;
    const remoteDeleted = rn?.deleted === true;
    const remoteIsContent = rn && !rn.deleted;

    if (!rn) {
      if (!exists && !localDeleted) action = null;
      else if (localDeleted) {
        // 状态先不改成墓碑：等推送 applied 之后执行层再记，推失败了下一轮才会重试
        action = { type: 'pushDelete' };
      }
      else if (!localChanged) action = null;
      else action = { type: 'pushLocal' };
    } else if (remoteIsContent) {
      if (!exists) {
        // 本地没有：拉下来。本地删了但远端又改了（rn.rev > st.rev）也走这里——另一端在我删之后又编辑了，以远端为准
        action = { type: 'writeRemote', content: rn.content, preferFile: null, createdAt: rn.createdAt };
        next = { rev: rn.rev, sha256: remoteHash, deleted: false, updatedAt: rn.updatedAt };
      } else if (!localChanged) {
        if (localHash === remoteHash && st.rev === rn.rev) action = null;
        else {
          action = { type: 'writeRemote', content: rn.content, preferFile: snapshot.files[noteId], createdAt: rn.createdAt };
          next = { rev: rn.rev, sha256: remoteHash, deleted: false, updatedAt: rn.updatedAt };
        }
      } else if (localHash === remoteHash) {
        action = null; next = { rev: rn.rev, sha256: remoteHash, deleted: false, updatedAt: rn.updatedAt };
      } else {
        action = { type: 'conflictThenWriteRemote', content: rn.content, preferFile: snapshot.files[noteId], createdAt: rn.createdAt };
        next = { rev: rn.rev, sha256: remoteHash, deleted: false, updatedAt: rn.updatedAt };
        conflicts[noteId] = true;
      }
    } else if (remoteDeleted) {
      if (!exists) { action = null; next = { rev: rn.rev, sha256: '', deleted: true, updatedAt: rn.updatedAt }; }
      else if (!localChanged) { action = { type: 'trashLocal' }; next = { rev: rn.rev, sha256: '', deleted: true, updatedAt: rn.updatedAt }; }
      else { action = { type: 'conflictThenTrash' }; next = { rev: rn.rev, sha256: '', deleted: true, updatedAt: rn.updatedAt }; conflicts[noteId] = true; }
    }
    if (action) actions[noteId] = action;
    if (JSON.stringify(next) !== JSON.stringify(st)) notes[noteId] = next;
  }

  // 置顶：按 noteId 各自 LWW，和 Swift 端一致
  const remotePinById = {};
  for (const p of remotePins) remotePinById[p.noteId] = p;
  const pinIds = new Set([...Object.keys(snapshot.pins), ...Object.keys(pins), ...Object.keys(remotePinById)]);
  for (const noteId of [...pinIds].sort()) {
    const pst = pins[noteId] || { pinned: false, updatedAt: 0 };
    const localTime = snapshot.pins[noteId];
    const localPinned = localTime !== undefined;
    const rp = remotePinById[noteId];
    const localPinChanged = localPinned !== pst.pinned || (localTime !== undefined && localTime !== pst.updatedAt);
    // 本地改动的时间一律取 now：.pins.json 不记时间，拿不到「何时点的」。不能用上次确认的时间，
    // 更不能用 0（新置顶会带着 1970 年的时间戳，永远输给任何带真实时间的远端记录）
    const changedAt = now;
    // 待推的置顶不改 pins：applied 之后执行层再记，推失败了下一轮才会重试
    if (rp) {
      if (localPinChanged && changedAt >= rp.updatedAt) {
        pushPins.push({ noteId, pinned: localPinned, updatedAt: changedAt });
      } else {
        if (localPinned !== rp.pinned) applyPins[noteId] = rp.pinned;
        pins[noteId] = { pinned: rp.pinned, updatedAt: rp.updatedAt };
      }
    } else if (localPinChanged) {
      pushPins.push({ noteId, pinned: localPinned, updatedAt: changedAt });
    }
  }

  const idsOf = (...types) => Object.keys(actions).filter((id) => types.includes(actions[id].type));
  const plan = {
    actions, conflicts, applyPins, pushPins,
    writeIds: idsOf('writeRemote', 'conflictThenWriteRemote'),
    trashIds: idsOf('trashLocal', 'conflictThenTrash'),
    pushIds: idsOf('pushLocal', 'pushDelete'),
    conflictIds: idsOf('conflictThenWriteRemote', 'conflictThenTrash'),
    notes, pins, cursor,
  };
  const parts = [];
  if (plan.writeIds.length) parts.push(`拉取 ${plan.writeIds.length} 篇`);
  if (plan.trashIds.length) parts.push(`删除 ${plan.trashIds.length} 篇`);
  if (plan.conflictIds.length) parts.push(`${plan.conflictIds.length} 篇冲突已另存`);
  const pushing = plan.pushIds.length + plan.conflictIds.length + plan.pushPins.length;
  if (pushing > 0) parts.push(`推送 ${pushing} 项`);
  plan.summary = parts.length ? parts.join('，') : '已是最新';
  return plan;
}

// ---------- 客户端：http 函数注入（WebView 里走原生桥，测试里直接 fetch） ----------
/**
 * @param {(method: string, url: string, headers: object, body: string|null) => Promise<{status: number, text: string}>} http
 * @param {{baseUrl: string, token: string, pageSize?: number}} options  pageSize：/changes 每页条数。鸿蒙端整页响应要经原生桥回传，页小一点保险
 */
export function makeClient(http, { baseUrl, token, pageSize = 0 }) {
  const base = String(baseUrl).replace(/\/+$/, '');
  async function request(method, path, body) {
    const headers = { Authorization: `Bearer ${token}`, Accept: 'application/json' };
    if (body !== null) headers['Content-Type'] = 'application/json';
    const res = await http(method, base + path, headers, body);
    if (res.status === 401) throw new SyncError('鉴权失败：请检查 Token', 'unauthorized');
    if (res.status < 200 || res.status >= 300) {
      let message = '';
      try { message = JSON.parse(res.text).error || ''; } catch { /* 非 JSON */ }
      if (res.status >= 500) throw new SyncError(`服务器错误 HTTP ${res.status}`, 'server');
      throw new SyncError(`服务器返回 HTTP ${res.status}${message ? `：${message}` : ''}`, 'http');
    }
    return JSON.parse(res.text);
  }
  const limit = Number.isSafeInteger(pageSize) && pageSize > 0 ? `&limit=${pageSize}` : '';
  return {
    async health() { return request('GET', '/api/v1/health', null); },
    async changes(since) {
      let cursor = since; const notes = []; const pins = [];
      let upper = null;
      for (let i = 0; i < 1000; i++) {
        const page = await request('GET', `/api/v1/changes?since=${cursor}${limit}`, null);
        if (Number.isSafeInteger(page.upper)) upper = page.upper;
        notes.push(...page.notes); pins.push(...page.pins); cursor = page.cursor;
        if (!page.hasMore) break;
      }
      // upper：服务端此刻的最大 seq（老服务端不回时为 null）。调用方拿它和本机见过的最大 seq 比，判断服务端有没有回滚
      return { cursor, notes, pins, upper };
    },
    async push(body) { return request('POST', '/api/v1/push', JSON.stringify(body)); },
  };
}
