// 给 e2e-local.sh 用：在本机起一个真实的服务端实例（HTTP、随机 Token、临时数据库），把地址和 Token 打到 stdout。
// 和生产部署的差别只有 TLS / Caddy / 限流，那几层由 deploy.sh 的自检覆盖。
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import { createInsecureServerForTests } from '../server.mjs';
import { Store } from '../store.mjs';

const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'shanji-e2e-local-'));
const store = Store.open(path.join(dir, 'shanji-sync.db'));
const token = crypto.randomBytes(32).toString('hex');
const { server } = createInsecureServerForTests({ store, token, log: () => {} });
server.listen(0, '127.0.0.1', () => {
  console.log(`READY http://127.0.0.1:${server.address().port} ${token}`);
});
