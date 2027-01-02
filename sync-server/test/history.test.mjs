import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { Store } from '../store.mjs';
import { runCli } from '../history.mjs';

function makeDb() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'shanji-cli-'));
  const dbFile = path.join(dir, 'shanji-sync.db');
  const store = Store.open(dbFile);
  store.applyNote({ noteId: 'n1', baseRev: 0, content: '# 周会记录\n第一版正文', createdAt: 1760000000000, updatedAt: 1760000001000 });
  store.applyNote({ noteId: 'n1', baseRev: 1, content: '# 周会记录\n不小心删了一大段', createdAt: 1760000000000, updatedAt: 1760000002000 });
  store.applyNote({ noteId: 'n2', baseRev: 0, content: '待删除的笔记', createdAt: 1760000000000, updatedAt: 1760000003000 });
  store.applyNote({ noteId: 'n2', baseRev: 1, deleted: true, content: '', updatedAt: 1760000004000 });
  store.close();
  return { dir, dbFile };
}

function invoke(args, dbFile) {
  let out = '';
  let err = '';
  const code = runCli(['--db', dbFile, ...args], {
    stdout: (s) => { out += s; },
    stderr: (s) => { err += s; },
    env: {},
  });
  return { code, out, err };
}

test('history CLI: list / log / show / restore --dry-run / restore 全流程', () => {
  const { dbFile } = makeDb();

  // list 默认包含已删除墓碑，--active 只列正常笔记
  const listAll = invoke(['list', '--json'], dbFile);
  assert.equal(listAll.code, 0, listAll.err);
  const allJson = JSON.parse(listAll.out);
  assert.equal(allJson.notes.length, 2);
  const n1 = allJson.notes.find((x) => x.noteId === 'n1');
  const n2 = allJson.notes.find((x) => x.noteId === 'n2');
  assert.equal(n1.rev, 2);
  assert.equal(n1.revisionCount, 1);
  assert.equal(n1.title, '周会记录');
  assert.equal(n2.deleted, true);
  assert.equal(n2.revisionCount, 1);

  const listActive = invoke(['list', '--active', '--json'], dbFile);
  assert.equal(listActive.code, 0);
  assert.deepEqual(JSON.parse(listActive.out).notes.map((x) => x.noteId), ['n1']);

  // log 展示当前版与归档版
  const logRes = invoke(['log', 'n1'], dbFile);
  assert.equal(logRes.code, 0, logRes.err);
  assert.match(logRes.out, /rev 2 \(当前\)/);
  assert.match(logRes.out, /rev 1 \(归档\)/);

  // show 查看历史正文
  const showRes = invoke(['show', 'n1', '1'], dbFile);
  assert.equal(showRes.code, 0, showRes.err);
  assert.match(showRes.out, /第一版正文/);

  // restore --dry-run 不改库
  const dryRes = invoke(['restore', 'n1', '1', '--dry-run'], dbFile);
  assert.equal(dryRes.code, 0, dryRes.err);
  assert.match(dryRes.out, /\[dry-run\]/);
  const checkBefore = Store.open(dbFile);
  const seqBefore = checkBefore.health().cursor;
  assert.equal(checkBefore.getNote('n1').rev, 2);
  checkBefore.close();

  // restore 真正回退 n1 到 rev 1，并把已删除的 n2 复活到 rev 1
  const r1 = invoke(['restore', 'n1', '1'], dbFile);
  assert.equal(r1.code, 0, r1.err);
  assert.match(r1.out, /rev 2 → rev 3/);

  const r2 = invoke(['restore', 'n2', '1', '--json'], dbFile);
  assert.equal(r2.code, 0, r2.err);
  const r2Json = JSON.parse(r2.out);
  assert.equal(r2Json.changed, true);
  assert.equal(r2Json.note.rev, 3);
  assert.equal(r2Json.note.deleted, false);
  assert.equal(r2Json.note.content, '待删除的笔记');

  // 验证客户端用之前的 cursor 拉 changes 可以直接收到两篇回退后的笔记
  const verify = Store.open(dbFile);
  const pulled = verify.changesSince(seqBefore);
  assert.deepEqual(
    pulled.notes.map((n) => [n.noteId, n.rev, n.deleted, n.content]),
    [
      ['n1', 3, false, '# 周会记录\n第一版正文'],
      ['n2', 3, false, '待删除的笔记'],
    ],
  );
  verify.close();
});

test('history CLI: 不存在的数据库、非法参数与不存在的版本返回非 0 退出码', () => {
  const missing = invoke(['list'], '/tmp/shanji-definitely-not-exists-xyz.db');
  assert.equal(missing.code, 1);
  assert.match(missing.err, /不存在/);

  const { dbFile } = makeDb();
  assert.equal(invoke(['show', 'n1'], dbFile).code, 1);
  assert.equal(invoke(['restore', 'n1', '0'], dbFile).code, 1);
  assert.equal(invoke(['restore', 'n1', '99'], dbFile).code, 1);
  assert.equal(invoke(['unknown-cmd'], dbFile).code, 1);
});
