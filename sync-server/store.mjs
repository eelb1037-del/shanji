// 同步服务端的存储层：SQLite（WAL）里每个 noteId 一行，带独立的 rev 和全局递增的 seq。
// 同步语义（乐观锁、删除墓碑、幂等重试、置顶 LWW）全部在这里，HTTP 层只做鉴权、限流和校验。
import { DatabaseSync } from 'node:sqlite';

export const PROTOCOL_VERSION = 1;
export const MAX_CONTENT_BYTES = 512 * 1024;   // 单篇正文上限
export const MAX_PAGE = 500;                   // /changes 单页最多返回的 seq 数
export const DEFAULT_MAX_REVISIONS = 50;       // 每篇笔记在 note_revisions 保留的历史版数（0 = 不限）

// 与两端 Vault v1 的 isValidNoteId 保持同一条规则
export function isValidNoteId(value) {
  if (typeof value !== 'string') return false;
  const length = [...value].length;
  return length >= 1 && length <= 128 && value !== '.' && value !== '..' && !/[/\\\0]/.test(value);
}

// 正文统一成 UTF-8 / LF：CRLF 当成同样的内容，幂等判断和 sha256 才对得上
export function normalizeContent(text) {
  return String(text).replace(/\r\n?/g, '\n');
}

export class SyncError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

export class Store {
  constructor(db, { maxRevisions = DEFAULT_MAX_REVISIONS, now = () => Date.now() } = {}) {
    if (!Number.isSafeInteger(maxRevisions) || maxRevisions < 0) {
      throw new Error('maxRevisions 必须是非负整数');
    }
    this.db = db;
    this.maxRevisions = maxRevisions;
    this.now = now;
    db.exec(`
      PRAGMA journal_mode = WAL;
      PRAGMA busy_timeout = 5000;
      PRAGMA synchronous = NORMAL;
      PRAGMA foreign_keys = ON;
      CREATE TABLE IF NOT EXISTS notes (
        note_id     TEXT PRIMARY KEY,
        rev         INTEGER NOT NULL,
        seq         INTEGER NOT NULL UNIQUE,
        content     TEXT NOT NULL,
        created_at  INTEGER,
        updated_at  INTEGER NOT NULL,
        deleted     INTEGER NOT NULL DEFAULT 0,
        deleted_at  INTEGER
      );
      CREATE INDEX IF NOT EXISTS idx_notes_seq ON notes(seq);
      CREATE TABLE IF NOT EXISTS note_revisions (
        id          INTEGER PRIMARY KEY AUTOINCREMENT,
        note_id     TEXT NOT NULL,
        rev         INTEGER NOT NULL,
        content     TEXT NOT NULL,
        created_at  INTEGER,
        updated_at  INTEGER NOT NULL,
        deleted     INTEGER NOT NULL DEFAULT 0,
        deleted_at  INTEGER,
        archived_at INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_revisions_note_rev ON note_revisions(note_id, rev DESC, id DESC);
      CREATE TABLE IF NOT EXISTS pins (
        note_id     TEXT PRIMARY KEY,
        pinned      INTEGER NOT NULL,
        updated_at  INTEGER NOT NULL,
        seq         INTEGER NOT NULL UNIQUE
      );
      CREATE INDEX IF NOT EXISTS idx_pins_seq ON pins(seq);
      CREATE TABLE IF NOT EXISTS meta (
        key   TEXT PRIMARY KEY,
        value INTEGER NOT NULL
      );
      INSERT OR IGNORE INTO meta(key, value) VALUES('seq', 0);
    `);
  }

  static open(file, options) {
    return new Store(new DatabaseSync(file), options);
  }

  close() {
    this.db.close();
  }

  // 在 BEGIN IMMEDIATE 事务里跑：并发请求串行化，seq 不会分配重复
  transaction(fn) {
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const result = fn();
      this.db.exec('COMMIT');
      return result;
    } catch (e) {
      this.db.exec('ROLLBACK');
      throw e;
    }
  }

  nextSeq() {
    this.db.exec("UPDATE meta SET value = value + 1 WHERE key = 'seq'");
    return this.db.prepare("SELECT value FROM meta WHERE key = 'seq'").get().value;
  }

  health() {
    const seq = this.db.prepare("SELECT value FROM meta WHERE key = 'seq'").get().value;
    const noteCount = this.db.prepare('SELECT COUNT(*) AS n FROM notes WHERE deleted = 0').get().n;
    return { ok: true, protocolVersion: PROTOCOL_VERSION, cursor: seq, noteCount };
  }

  // 某个 seq 之后的全局变更流，按 seq 升序分页。notes 和 pins 共用一个序列，所以一次循环就能追平
  changesSince(since, limit = MAX_PAGE) {
    if (!Number.isSafeInteger(since) || since < 0) throw new SyncError(400, 'since 必须是非负整数');
    const max = Math.min(Math.max(Number(limit) || MAX_PAGE, 1), MAX_PAGE);
    const upper = this.db.prepare("SELECT value FROM meta WHERE key = 'seq'").get().value;
    // 以本次读到的 seq 上界为准分页，中途进来的变更留给下一次。
    // UNION 的列名取自第一条 SELECT：两条的列必须按位置一一对应、名字相同，否则置顶的值会落到名叫 content 的列上
    const page = this.db.prepare(
      'SELECT seq, 1 AS kind, note_id, rev, content, created_at, updated_at, deleted, deleted_at FROM notes WHERE seq > ? AND seq <= ?'
      + ' UNION ALL SELECT seq, 2 AS kind, note_id, NULL AS rev, pinned AS content, NULL AS created_at, updated_at, NULL AS deleted, NULL AS deleted_at'
      + ' FROM pins WHERE seq > ? AND seq <= ?'
      + ' ORDER BY seq LIMIT ?',
    ).all(since, upper, since, upper, max + 1);
    const hasMore = page.length > max;
    const rows = page.slice(0, max);
    const cursor = rows.length ? rows[rows.length - 1].seq : since;
    const notes = [];
    const pins = [];
    for (const r of rows) {
      if (r.kind === 1) {
        notes.push({
          noteId: r.note_id, rev: r.rev, seq: r.seq, content: r.deleted ? '' : r.content,
          createdAt: r.created_at, updatedAt: r.updated_at,
          deleted: !!r.deleted, deletedAt: r.deleted_at,
        });
      } else {
        // 置顶的值在 content 列里（见上）：1/0，只有严格等于 1 才算置顶
        pins.push({ noteId: r.note_id, pinned: r.content === 1, updatedAt: r.updated_at, seq: r.seq });
      }
    }
    return { cursor, hasMore, upper, notes, pins };
  }

  getNote(noteId) {
    const r = this.db.prepare('SELECT * FROM notes WHERE note_id = ?').get(noteId);
    if (!r) return null;
    return {
      noteId: r.note_id, rev: r.rev, seq: r.seq, content: r.deleted ? '' : r.content,
      createdAt: r.created_at, updatedAt: r.updated_at, deleted: !!r.deleted, deletedAt: r.deleted_at,
    };
  }

  // 返回给客户端的冲突详情不带 seq 之类内部字段以外的 surprise：完整一份 serverNote
  static clientNote(n) {
    return {
      noteId: n.noteId, rev: n.rev, seq: n.seq, content: n.content, createdAt: n.createdAt,
      updatedAt: n.updatedAt, deleted: n.deleted, deletedAt: n.deletedAt,
    };
  }

  static isInteger(v) { return Number.isSafeInteger(v); }

  // 一次 push 的一个条目。逐条判定、互不拖累：一条非法不回滚其它条目（整批在一个事务里，但非法的只返回错误）
  applyNote(raw) {
    if (!raw || typeof raw !== 'object') return { status: 'error', message: '条目不是对象' };
    const { noteId } = raw;
    if (!isValidNoteId(noteId)) return { status: 'error', message: 'noteId 无效' };
    const baseRev = raw.baseRev;
    if (!Number.isSafeInteger(baseRev) || baseRev < 0) return { status: 'error', message: 'baseRev 必须是非负整数' };
    const deleted = raw.deleted === true;
    const content = deleted ? '' : normalizeContent(raw.content ?? '');
    if (!deleted && typeof raw.content !== 'string') return { status: 'error', message: 'content 必须是字符串' };
    if (Buffer.byteLength(content, 'utf8') > MAX_CONTENT_BYTES) return { status: 'error', message: '正文超过大小上限' };
    const updatedAt = raw.updatedAt;
    if (!Number.isSafeInteger(updatedAt) || updatedAt < 0) return { status: 'error', message: 'updatedAt 必须是非负整数毫秒' };
    let createdAt = raw.createdAt ?? null;
    if (createdAt !== null && (!Number.isSafeInteger(createdAt) || createdAt < 0)) return { status: 'error', message: 'createdAt 必须是非负整数毫秒或 null' };
    const existing = this.getNote(noteId);

    if (!existing) {
      // 客户端以为服务端有这条（baseRev > 0），这里却没有——多半是服务端从备份恢复过。
      // 不能按新建悄悄把 rev 重置成 1：返回 conflict 且 serverNote 为 null，客户端按「服务端没有」重新推
      if (baseRev !== 0) return { status: 'conflict', noteId, serverNote: null };
      // 删除一个服务端从没见过的 noteId 也记成墓碑，免得另一台设备之后把旧内容推上来把它复活
      this.#insert(noteId, deleted, createdAt, updatedAt, deleted ? '' : content);
      const n = this.getNote(noteId);
      return { status: 'applied', noteId, rev: n.rev, seq: n.seq };
    }

    if (existing.rev === baseRev) {
      if (deleted) this.#tombstone(noteId, updatedAt);
      else this.#update(noteId, content, createdAt, updatedAt);
      const n = this.getNote(noteId);
      return { status: 'applied', noteId, rev: n.rev, seq: n.seq };
    }

    // 服务端已有更新的版本。内容已经一致的话当作幂等重试，否则拒绝覆盖
    if (existing.deleted === deleted && (deleted || existing.content === content)) {
      return { status: 'applied', noteId, rev: existing.rev, seq: existing.seq };
    }
    return { status: 'conflict', noteId, serverNote: Store.clientNote(existing) };
  }

  #insert(noteId, deleted, createdAt, updatedAt, content = '') {
    const seq = this.nextSeq();
    this.db.prepare('INSERT INTO notes(note_id, rev, seq, content, created_at, updated_at, deleted, deleted_at) VALUES(?, 1, ?, ?, ?, ?, ?, ?)')
      .run(noteId, seq, content, createdAt, updatedAt, deleted ? 1 : 0, deleted ? updatedAt : null);
  }

  #archiveCurrent(noteId) {
    const cur = this.db.prepare('SELECT * FROM notes WHERE note_id = ?').get(noteId);
    if (!cur) return;
    this.db.prepare(
      'INSERT INTO note_revisions(note_id, rev, content, created_at, updated_at, deleted, deleted_at, archived_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?)',
    ).run(cur.note_id, cur.rev, cur.content, cur.created_at, cur.updated_at, cur.deleted, cur.deleted_at, this.now());
    if (this.maxRevisions > 0) {
      this.db.prepare(
        'DELETE FROM note_revisions WHERE note_id = ? AND id NOT IN (SELECT id FROM note_revisions WHERE note_id = ? ORDER BY id DESC LIMIT ?)',
      ).run(noteId, noteId, this.maxRevisions);
    }
  }

  #tombstone(noteId, updatedAt) {
    this.#archiveCurrent(noteId);
    const seq = this.nextSeq();
    this.db.prepare('UPDATE notes SET rev = rev + 1, seq = ?, content = ?, updated_at = ?, deleted = 1, deleted_at = ? WHERE note_id = ?')
      .run(seq, '', updatedAt, updatedAt, noteId);
  }

  #update(noteId, content, createdAt, updatedAt) {
    this.#archiveCurrent(noteId);
    const seq = this.nextSeq();
    // createdAt：客户端传了值就以客户端为准；传 null 就保留服务端已有的。
    // deleted/deleted_at 必须一起清掉：带着正确 baseRev 来更新一篇已删的笔记就是「恢复」，
    // 不清的话正文写进去了但读出来还是墓碑（content 被当成空），等于把这次恢复悄悄吞掉
    this.db.prepare('UPDATE notes SET rev = rev + 1, seq = ?, content = ?, created_at = COALESCE(?, created_at), updated_at = ?, deleted = 0, deleted_at = NULL WHERE note_id = ?')
      .run(seq, content, createdAt, updatedAt, noteId);
  }

  applyPin(raw) {
    if (!raw || typeof raw !== 'object') return { status: 'error', message: '条目不是对象' };
    const { noteId } = raw;
    if (!isValidNoteId(noteId)) return { status: 'error', message: '条目的 noteId 无效' };
    if (typeof raw.pinned !== 'boolean') return { status: 'error', message: 'pinned 必须是布尔值' };
    if (!Number.isSafeInteger(raw.updatedAt) || raw.updatedAt < 0) return { status: 'error', message: 'updatedAt 必须是非负整数毫秒' };
    const existing = this.db.prepare('SELECT * FROM pins WHERE note_id = ?').get(noteId);
    // 按 noteId 各自做 LWW：时间新的赢；同一毫秒置顶优先于取消置顶
    if (existing && (raw.updatedAt < existing.updated_at || (raw.updatedAt === existing.updated_at && !raw.pinned))) {
      return { status: 'applied', noteId, pinned: !!existing.pinned, updatedAt: existing.updated_at, seq: existing.seq };
    }
    if (existing && existing.pinned === (raw.pinned ? 1 : 0) && existing.updated_at === raw.updatedAt) {
      return { status: 'applied', noteId, pinned: !!existing.pinned, updatedAt: existing.updated_at, seq: existing.seq };
    }
    const seq = this.nextSeq();
    this.db.prepare(`INSERT INTO pins(note_id, pinned, updated_at, seq) VALUES(?, ?, ?, ?)
      ON CONFLICT(note_id) DO UPDATE SET pinned = excluded.pinned, updated_at = excluded.updated_at, seq = excluded.seq`)
      .run(noteId, raw.pinned ? 1 : 0, raw.updatedAt, seq);
    return { status: 'applied', noteId, pinned: raw.pinned, updatedAt: raw.updatedAt, seq };
  }

  // 列出全部笔记（含墓碑）及各自的历史版本数，供 history CLI 查看
  listNotes({ includeDeleted = true } = {}) {
    const where = includeDeleted ? '' : 'WHERE n.deleted = 0';
    const rows = this.db.prepare(
      `SELECT n.note_id, n.rev, n.seq, n.content, n.created_at, n.updated_at, n.deleted, n.deleted_at,
              (SELECT COUNT(*) FROM note_revisions r WHERE r.note_id = n.note_id) AS revision_count
       FROM notes n ${where}
       ORDER BY n.updated_at DESC, n.seq DESC`,
    ).all();
    return rows.map((r) => ({
      noteId: r.note_id,
      rev: r.rev,
      seq: r.seq,
      content: r.deleted ? '' : r.content,
      createdAt: r.created_at,
      updatedAt: r.updated_at,
      deleted: !!r.deleted,
      deletedAt: r.deleted_at,
      revisionCount: r.revision_count,
    }));
  }

  // 列出某篇笔记在 note_revisions 中的历史快照（按归档倒序）
  listRevisions(noteId, { limit = 50 } = {}) {
    if (!isValidNoteId(noteId)) throw new SyncError(400, 'noteId 无效');
    const max = Math.min(Math.max(Number(limit) || 50, 1), 1000);
    const rows = this.db.prepare(
      'SELECT * FROM note_revisions WHERE note_id = ? ORDER BY id DESC LIMIT ?',
    ).all(noteId, max);
    return rows.map((r) => ({
      id: r.id,
      noteId: r.note_id,
      rev: r.rev,
      content: r.deleted ? '' : r.content,
      createdAt: r.created_at,
      updatedAt: r.updated_at,
      deleted: !!r.deleted,
      deletedAt: r.deleted_at,
      archivedAt: r.archived_at,
    }));
  }

  // 查某个特定版本（可查当前版，也可查历史归档版）
  getRevision(noteId, rev) {
    if (!isValidNoteId(noteId)) throw new SyncError(400, 'noteId 无效');
    if (!Number.isSafeInteger(rev) || rev < 1) throw new SyncError(400, 'rev 必须是正整数');
    const cur = this.getNote(noteId);
    if (cur && cur.rev === rev) {
      return { ...cur, current: true, archivedAt: null };
    }
    const r = this.db.prepare(
      'SELECT * FROM note_revisions WHERE note_id = ? AND rev = ? ORDER BY id DESC LIMIT 1',
    ).get(noteId, rev);
    if (!r) return null;
    return {
      id: r.id,
      noteId: r.note_id,
      rev: r.rev,
      content: r.deleted ? '' : r.content,
      createdAt: r.created_at,
      updatedAt: r.updated_at,
      deleted: !!r.deleted,
      deletedAt: r.deleted_at,
      archivedAt: r.archived_at,
      current: false,
    };
  }

  // 将某篇笔记回退到指定历史版本：
  // 绝不倒退 rev/seq，而是先归档当前版，再以 rev + 1、新 seq 向前发布，
  // 这样 Mac / 鸿蒙客户端无需改协议，下一轮拉 changes 就会平滑采纳回退结果，且回退本身也可撤销
  restoreRevision(noteId, targetRev, { now = this.now() } = {}) {
    if (!isValidNoteId(noteId)) throw new SyncError(400, 'noteId 无效');
    if (!Number.isSafeInteger(targetRev) || targetRev < 1) throw new SyncError(400, 'rev 必须是正整数');
    if (!Number.isSafeInteger(now) || now < 0) throw new SyncError(400, 'now 必须是非负整数毫秒');
    return this.transaction(() => {
      const current = this.getNote(noteId);
      if (!current) throw new SyncError(404, `笔记不存在：${noteId}`);
      if (current.rev === targetRev) {
        return { changed: false, note: current, fromRev: current.rev, targetRev };
      }
      const r = this.db.prepare(
        'SELECT * FROM note_revisions WHERE note_id = ? AND rev = ? ORDER BY id DESC LIMIT 1',
      ).get(noteId, targetRev);
      if (!r) throw new SyncError(404, `找不到 ${noteId} 的 rev ${targetRev} 历史版本`);
      const targetDeleted = !!r.deleted;
      const targetContent = targetDeleted ? '' : r.content;
      if (current.deleted === targetDeleted && (targetDeleted || current.content === targetContent)) {
        return { changed: false, note: current, fromRev: current.rev, targetRev };
      }
      if (targetDeleted) {
        this.#tombstone(noteId, now);
      } else {
        this.#update(noteId, targetContent, r.created_at, now);
      }
      return { changed: true, note: this.getNote(noteId), fromRev: current.rev, targetRev };
    });
  }

  // 把一份导出的 Vault 目录导入成初始数据（首次上线时用，见 deploy/README）
  importInitial(notes) {
    return this.transaction(() => notes.map((n) => this.applyNote({ ...n, baseRev: 0 })));
  }

  // 备份/调试用：导出成一个 JSON
  exportAll() {
    return {
      protocolVersion: PROTOCOL_VERSION,
      seq: this.db.prepare("SELECT value FROM meta WHERE key = 'seq'").get().value,
      notes: this.db.prepare('SELECT * FROM notes ORDER BY seq').all(),
      pins: this.db.prepare('SELECT * FROM pins ORDER BY seq').all(),
      revisions: this.db.prepare('SELECT * FROM note_revisions ORDER BY id').all(),
    };
  }
}
