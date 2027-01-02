// 在服务器上运行：把正在被服务使用的 SQLite 库在线备份成一致的快照文件。
// 用法：node backup-snapshot.mjs <源库> <目标文件>
// 用 node:sqlite 的 backup()（sqlite 在线备份 API），服务在跑的时候也能拿到一致的副本。
import { DatabaseSync, backup } from 'node:sqlite';

const [src, dst] = process.argv.slice(2);
if (!src || !dst) {
  console.error('用法：node backup-snapshot.mjs <源库> <目标文件>');
  process.exit(2);
}
const db = new DatabaseSync(src, { readOnly: true });
try {
  await backup(db, dst);
  const check = new DatabaseSync(dst, { readOnly: true });
  const notes = check.prepare('SELECT COUNT(*) AS n FROM notes').get().n;
  const seq = check.prepare("SELECT value FROM meta WHERE key = 'seq'").get().value;
  check.close();
  console.log(`snapshot ok: ${dst} notes=${notes} seq=${seq}`);
} finally {
  db.close();
}
