#!/usr/bin/env node
// 闪记同步服务端历史查看与一键回退命令行工具（零依赖，直接操作 SQLite WAL，无需停服务）。
// 用法：
//   node history.mjs list [--active] [--json] [--db <path>]
//   node history.mjs log <noteId> [--limit <N>] [--json] [--db <path>]
//   node history.mjs show <noteId> <rev> [--json] [--db <path>]
//   node history.mjs restore <noteId> <rev> [--dry-run] [--json] [--db <path>]
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { Store, SyncError } from './store.mjs';

const USAGE = `闪记同步服务端历史与回退工具

用法:
  node history.mjs list [--active] [--json] [--db <路径>]
      列出服务端所有笔记（含已删除墓碑）、当前 rev、历史版数与首行预览
  node history.mjs log <noteId> [--limit <N>] [--json] [--db <路径>]
      查看某篇笔记的当前版本与全部历史归档
  node history.mjs show <noteId> <rev> [--json] [--db <路径>]
      打印指定版本的完整正文（只读，不修改数据库）
  node history.mjs restore <noteId> <rev> [--dry-run] [--json] [--db <路径>]
      回退到指定历史版本（先归档当前版，再以 rev+1 向前发布，Mac/鸿蒙自动同步）

默认数据库: $SHANJI_SYNC_DB 或脚本同级目录下的 data/shanji-sync.db
`;

function pad2(n) {
  return String(n).padStart(2, '0');
}

export function formatTime(ms) {
  if (!Number.isSafeInteger(ms)) return '-';
  const d = new Date(ms);
  return `${d.getFullYear()}-${pad2(d.getMonth() + 1)}-${pad2(d.getDate())} ${pad2(d.getHours())}:${pad2(d.getMinutes())}:${pad2(d.getSeconds())}`;
}

export function previewTitle(content, deleted) {
  if (deleted) return '(已删除)';
  const line = String(content || '').split('\n').map((s) => s.trim()).find((s) => s.length > 0) || '(空笔记)';
  const clean = line.replace(/^#+\s*/, '') || line;
  const chars = [...clean];
  return chars.length > 36 ? `${chars.slice(0, 36).join('')}…` : clean;
}

function charCount(content, deleted) {
  if (deleted) return 0;
  return [...String(content || '')].length;
}

function parseArgs(argv) {
  const positionals = [];
  const flags = { json: false, active: false, dryRun: false, db: null, limit: 50, help: false };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '-h' || a === '--help') { flags.help = true; continue; }
    if (a === '--json') { flags.json = true; continue; }
    if (a === '--active') { flags.active = true; continue; }
    if (a === '--dry-run') { flags.dryRun = true; continue; }
    if (a === '--db') {
      if (i + 1 >= argv.length) throw new SyncError(400, '--db 需要路径参数');
      flags.db = argv[++i];
      continue;
    }
    if (a === '--limit') {
      if (i + 1 >= argv.length || !/^\d+$/.test(argv[i + 1])) throw new SyncError(400, '--limit 需要正整数');
      flags.limit = Number(argv[++i]);
      continue;
    }
    if (a.startsWith('-')) throw new SyncError(400, `未知参数：${a}`);
    positionals.push(a);
  }
  return { cmd: positionals[0] || '', args: positionals.slice(1), flags };
}

function parsePositiveInt(raw, label) {
  if (!raw || !/^[1-9]\d*$/.test(raw)) throw new SyncError(400, `${label} 必须是正整数`);
  return Number(raw);
}

export function runCli(argv, { stdout = (s) => process.stdout.write(s), stderr = (s) => process.stderr.write(s), env = process.env, defaultDb } = {}) {
  let parsed;
  try {
    parsed = parseArgs(argv);
  } catch (e) {
    stderr(`错误: ${e.message}\n\n${USAGE}`);
    return 1;
  }

  const { cmd, args, flags } = parsed;
  if (flags.help || !cmd || cmd === 'help') {
    stdout(USAGE);
    return 0;
  }

  const here = path.dirname(fileURLToPath(import.meta.url));
  const dbFile = flags.db || env.SHANJI_SYNC_DB || defaultDb || path.join(here, 'data', 'shanji-sync.db');
  if (!fs.existsSync(dbFile)) {
    stderr(`错误: 数据库文件不存在：${dbFile}\n`);
    return 1;
  }

  let store;
  try {
    const rawMaxRev = env.SHANJI_SYNC_MAX_REVISIONS;
    const storeOptions = rawMaxRev !== undefined && rawMaxRev !== '' ? { maxRevisions: Number(rawMaxRev) } : {};
    store = Store.open(dbFile, storeOptions);
    if (cmd === 'list') {
      const notes = store.listNotes({ includeDeleted: !flags.active });
      if (flags.json) {
        stdout(`${JSON.stringify({ ok: true, notes: notes.map((n) => ({ noteId: n.noteId, rev: n.rev, seq: n.seq, deleted: n.deleted, updatedAt: n.updatedAt, revisionCount: n.revisionCount, chars: charCount(n.content, n.deleted), title: previewTitle(n.content, n.deleted) })) }, null, 2)}\n`);
        return 0;
      }
      if (notes.length === 0) {
        stdout('服务端当前没有笔记。\n');
        return 0;
      }
      stdout(`共 ${notes.length} 篇笔记：\n`);
      for (const n of notes) {
        const tag = n.deleted ? '[已删除]' : '[正常]  ';
        stdout(`  ${tag} ${n.noteId}  rev=${n.rev}  历史=${n.revisionCount}版  ${charCount(n.content, n.deleted)}字  ${formatTime(n.updatedAt)}  ${previewTitle(n.content, n.deleted)}\n`);
      }
      return 0;
    }

    if (cmd === 'log') {
      const noteId = args[0];
      if (!noteId) throw new SyncError(400, '用法: node history.mjs log <noteId>');
      const current = store.getNote(noteId);
      const revisions = store.listRevisions(noteId, { limit: flags.limit });
      if (!current && revisions.length === 0) throw new SyncError(404, `笔记不存在：${noteId}`);
      if (flags.json) {
        stdout(`${JSON.stringify({
          ok: true,
          noteId,
          current: current ? { ...current, chars: charCount(current.content, current.deleted), title: previewTitle(current.content, current.deleted) } : null,
          revisions: revisions.map((r) => ({ ...r, chars: charCount(r.content, r.deleted), title: previewTitle(r.content, r.deleted) })),
        }, null, 2)}\n`);
        return 0;
      }
      stdout(`笔记 ${noteId} 的版本历史：\n`);
      if (current) {
        const state = current.deleted ? '已删除' : `${charCount(current.content, false)}字`;
        stdout(`  * rev ${current.rev} (当前)   ${formatTime(current.updatedAt)}  ${state}  ${previewTitle(current.content, current.deleted)}\n`);
      }
      if (revisions.length === 0) {
        stdout('  （暂无历史归档：下次更新或删除该笔记后会自动记录旧版）\n');
      } else {
        for (const r of revisions) {
          const state = r.deleted ? '已删除' : `${charCount(r.content, false)}字`;
          stdout(`    rev ${r.rev} (归档)   更新:${formatTime(r.updatedAt)}  归档:${formatTime(r.archivedAt)}  ${state}  ${previewTitle(r.content, r.deleted)}\n`);
        }
      }
      return 0;
    }

    if (cmd === 'show') {
      const noteId = args[0];
      if (!noteId || !args[1]) throw new SyncError(400, '用法: node history.mjs show <noteId> <rev>');
      const rev = parsePositiveInt(args[1], 'rev');
      const entry = store.getRevision(noteId, rev);
      if (!entry) throw new SyncError(404, `找不到 ${noteId} 的 rev ${rev}`);
      if (flags.json) {
        stdout(`${JSON.stringify({ ok: true, revision: entry }, null, 2)}\n`);
        return 0;
      }
      stdout(`# ${entry.noteId} · rev ${entry.rev}${entry.current ? '（当前）' : '（历史归档）'}\n`);
      stdout(`# 状态: ${entry.deleted ? '已删除（墓碑）' : `正常（${charCount(entry.content, false)} 字）`}  更新时间: ${formatTime(entry.updatedAt)}${entry.archivedAt ? `  归档时间: ${formatTime(entry.archivedAt)}` : ''}\n`);
      if (!entry.deleted) {
        stdout('---\n');
        stdout(entry.content.endsWith('\n') ? entry.content : `${entry.content}\n`);
      }
      return 0;
    }

    if (cmd === 'restore') {
      const noteId = args[0];
      if (!noteId || !args[1]) throw new SyncError(400, '用法: node history.mjs restore <noteId> <rev>');
      const rev = parsePositiveInt(args[1], 'rev');
      if (flags.dryRun) {
        const current = store.getNote(noteId);
        if (!current) throw new SyncError(404, `笔记不存在：${noteId}`);
        const target = store.getRevision(noteId, rev);
        if (!target) throw new SyncError(404, `找不到 ${noteId} 的 rev ${rev} 历史版本`);
        const wouldChange = current.rev !== rev && !(current.deleted === target.deleted && (current.deleted || current.content === target.content));
        if (flags.json) {
          stdout(`${JSON.stringify({ ok: true, dryRun: true, wouldChange, fromRev: current.rev, targetRev: rev, targetTitle: previewTitle(target.content, target.deleted) }, null, 2)}\n`);
        } else if (!wouldChange) {
          stdout(`[dry-run] 无需回退：${noteId} 当前（rev ${current.rev}）与 rev ${rev} 内容一致。\n`);
        } else {
          stdout(`[dry-run] 将把 ${noteId} 从 rev ${current.rev}（${previewTitle(current.content, current.deleted)}）回退为 rev ${rev}（${previewTitle(target.content, target.deleted)}），生成 rev ${current.rev + 1}。未写入数据库。\n`);
        }
        return 0;
      }
      const res = store.restoreRevision(noteId, rev);
      if (flags.json) {
        stdout(`${JSON.stringify({ ok: true, ...res }, null, 2)}\n`);
        return 0;
      }
      if (!res.changed) {
        stdout(`无需回退：${noteId} 当前（rev ${res.fromRev}）与 rev ${res.targetRev} 内容一致。\n`);
      } else {
        stdout(`✅ 已回退 ${noteId}：rev ${res.fromRev} → rev ${res.note.rev}（恢复自 rev ${res.targetRev}，seq=${res.note.seq}）。\n`);
        stdout('原当前版本已自动归档；Mac / 鸿蒙将在下一轮同步（30 秒内或切回前台）自动更新。\n');
      }
      return 0;
    }

    stderr(`错误: 未知子命令：${cmd}\n\n${USAGE}`);
    return 1;
  } catch (e) {
    if (e instanceof SyncError) {
      stderr(`错误: ${e.message}\n`);
      return 1;
    }
    stderr(`执行失败: ${e.message}\n`);
    return 1;
  } finally {
    if (store) store.close();
  }
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  process.exit(runCli(process.argv.slice(2)));
}
