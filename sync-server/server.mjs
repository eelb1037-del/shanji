// 同步服务端 HTTP 层：HTTPS + Bearer 鉴权 + 限流 + 请求校验。同步语义都在 store.mjs。
import fs from 'node:fs';
import path from 'node:path';
import http from 'node:http';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { Store, SyncError } from './store.mjs';

export const MAX_BODY_BYTES = 2 * 1024 * 1024;     // 单次请求体上限
export const MAX_BATCH = 500;                      // 一次 push 最多多少条
const AUTH_WINDOW_MS = 60_000;
const AUTH_MAX_FAILURES = 10;                      // 每个 IP 每分钟最多几次鉴权失败

export function timingSafeEqualHex(a, b) {
  const ba = Buffer.from(String(a), 'utf8');
  const bb = Buffer.from(String(b), 'utf8');
  if (ba.length !== bb.length) {
    // 长度不同也走一次比较，耗时不因长度泄露信息
    crypto.timingSafeEqual(ba, ba);
    return false;
  }
  return crypto.timingSafeEqual(ba, bb);
}

function sendJson(res, status, payload) {
  const body = Buffer.from(JSON.stringify(payload), 'utf8');
  res.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': body.length,
    'Cache-Control': 'no-store',
    'X-Content-Type-Options': 'nosniff',
  });
  res.end(body);
}

function readJsonBody(req, limit = MAX_BODY_BYTES) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let size = 0;
    let done = false;
    req.on('data', (c) => {
      if (done) return;
      size += c.length;
      if (size > limit) {
        done = true;
        reject(new SyncError(413, '请求体过大'));
        req.destroy();
        return;
      }
      chunks.push(c);
    });
    req.on('end', () => {
      if (done) return;
      done = true;
      if (chunks.length === 0) return resolve({});
      try {
        resolve(JSON.parse(Buffer.concat(chunks).toString('utf8')));
      } catch {
        reject(new SyncError(400, '请求体不是合法 JSON'));
      }
    });
    req.on('error', (e) => { if (!done) { done = true; reject(new SyncError(400, `读取请求体失败：${e.message}`)); } });
  });
}

export function createApp({ store, token, authFailures = new Map(), now = () => Date.now(), log = console.error, trustProxy = false }) {
  if (typeof token !== 'string' || !/^[0-9a-f]{64}$/.test(token)) {
    throw new Error('SHANJI_SYNC_TOKEN 必须是 64 位十六进制（openssl rand -hex 32）');
  }

  // 限流按客户端 IP 计数。请求经过 Caddy 转发时 socket 地址永远是 127.0.0.1，
  // 所以只在请求确实来自回环地址、且开了 trustProxy 时才认 X-Forwarded-For——
  // 且只认**末尾**一项：客户端可以自己带一个伪造的 X-Forwarded-For，Caddy 不会替换它，
  // 而是把真实来源追加在后面（"<伪造>, <真实>"）。取第一项的话攻击者每次换个假头就能绕过限流
  function clientIp(req) {
    const remote = req.socket.remoteAddress || 'unknown';
    if (trustProxy && (remote === '127.0.0.1' || remote === '::1' || remote === '::ffff:127.0.0.1')) {
      const parts = String(req.headers['x-forwarded-for'] || '').split(',');
      const last = parts[parts.length - 1].trim();
      if (last) return last;
    }
    return remote;
  }

  function authorized(req) {
    const h = req.headers.authorization || '';
    if (!h.startsWith('Bearer ')) return false;
    const presented = h.slice(7).trim();
    // 格式不对的直接拒绝，不进入常量时间比较
    if (!/^[0-9a-f]{64}$/.test(presented)) return false;
    return timingSafeEqualHex(presented, token);
  }

  function rateLimited(ip) {
    const entry = authFailures.get(ip);
    if (!entry) return false;
    if (now() - entry.first >= AUTH_WINDOW_MS) { authFailures.delete(ip); return false; }
    return entry.count >= AUTH_MAX_FAILURES;
  }

  // 记一次鉴权失败。表只按 IP 增长：公网上被多 IP 扫描时过期条目没人删会一直占着内存，
  // 所以超过 AUTH_TABLE_MAX 条时顺手把过期的清掉
  const AUTH_TABLE_MAX = 1000;
  function recordFailure(ip) {
    const t = now();
    if (authFailures.size >= AUTH_TABLE_MAX) {
      for (const [key, value] of authFailures) if (t - value.first >= AUTH_WINDOW_MS) authFailures.delete(key);
    }
    const entry = authFailures.get(ip);
    if (entry && t - entry.first < AUTH_WINDOW_MS) entry.count += 1;
    else authFailures.set(ip, { first: t, count: 1 });
  }

  async function handle(req, res) {
    const ip = clientIp(req);
    const url = new URL(req.url, 'https://sync.invalid');
    const pathname = url.pathname;
    const method = req.method;

    // 所有接口（包括 health）都要鉴权：不然任何人都能探测服务在不在、有多少篇笔记
    if (rateLimited(ip) || !authorized(req)) {
      if (!rateLimited(ip)) recordFailure(ip);
      return sendJson(res, 401, { ok: false, error: '鉴权失败' });
    }

    try {
      if (method === 'GET' && pathname === '/api/v1/health') {
        return sendJson(res, 200, store.health());
      }
      if (method === 'GET' && pathname === '/api/v1/changes') {
        const raw = url.searchParams.get('since');
        const since = raw === null ? 0 : Number(raw);
        if (raw !== null && !/^\d+$/.test(raw)) throw new SyncError(400, 'since 必须是非负整数');
        // limit 可选；store 里会夹到 1..500
        const rawLimit = url.searchParams.get('limit');
        let limit;
        if (rawLimit !== null) {
          if (!/^\d+$/.test(rawLimit)) throw new SyncError(400, 'limit 必须是正整数');
          limit = Number(rawLimit);
        }
        const page = store.changesSince(since, limit);
        return sendJson(res, 200, {
          ok: true, cursor: page.cursor, hasMore: page.hasMore, notes: page.notes, pins: page.pins,
          // 服务端此刻的最大 seq：客户端的游标比它还大 = 服务端从备份恢复过，要从头拉
          upper: page.upper,
        });
      }
      if (method === 'POST' && pathname === '/api/v1/push') {
        const body = await readJsonBody(req);
        if (!body || typeof body !== 'object' || Array.isArray(body)) throw new SyncError(400, '请求体必须是对象');
        const notes = body.notes === undefined ? [] : body.notes;
        const pins = body.pins === undefined ? [] : body.pins;
        if (!Array.isArray(notes)) throw new SyncError(400, 'notes 必须是数组');
        if (!Array.isArray(pins)) throw new SyncError(400, 'pins 必须是数组');
        if (notes.length > MAX_BATCH || pins.length > MAX_BATCH) throw new SyncError(400, `一次最多推送 ${MAX_BATCH} 条`);
        // 整批在一个事务里：每条逐个判定，任何一条 applied 都和它的 seq 一起落地
        const result = store.transaction(() => ({
          notes: notes.map((n) => store.applyNote(n)),
          pins: pins.map((p) => store.applyPin(p)),
        }));
        return sendJson(res, 200, { ok: true, ...result });
      }
      return sendJson(res, 404, { ok: false, error: '没有这个接口' });
    } catch (e) {
      if (e instanceof SyncError) return sendJson(res, e.status, { ok: false, error: e.message });
      log('sync-server 处理请求出错:', e);
      return sendJson(res, 500, { ok: false, error: '服务端内部错误' });
    }
  }
  return { handle };
}

export function createServer({ store, token, host = '127.0.0.1', port = 8446, now, log, trustProxy = true }) {
  const app = createApp({ store, token, now, log, trustProxy });
  // 明文 HTTP，只监听回环地址：TLS 由前面的 Caddy 终止（它用 ACME 给公网 IP 签正式证书）。
  // 不要把它改成监听 0.0.0.0，那样 Token 和笔记正文会在公网上明文传输
  const server = http.createServer((req, res) => {
    app.handle(req, res).catch((e) => log('未捕获:', e));
  });
  server.requestTimeout = 30_000;
  server.headersTimeout = 20_000;
  server.listen(port, host);
  return server;
}

export function createInsecureServerForTests({ store, token, now, log, trustProxy = false }) {
  const app = createApp({ store, token, now, log, trustProxy });
  const server = http.createServer((req, res) => {
    app.handle(req, res).catch((e) => log('未捕获:', e));
  });
  return { server, app };
}

export async function main() {
  // 默认把数据库放在服务目录下的 data/（systemd 单元只允许写这里），用环境变量可以覆盖
  const here = path.dirname(fileURLToPath(import.meta.url));
  const dbFile = process.env.SHANJI_SYNC_DB || path.join(here, 'data', 'shanji-sync.db');
  const token = process.env.SHANJI_SYNC_TOKEN;
  const host = process.env.SHANJI_SYNC_HOST || '127.0.0.1';
  const port = Number(process.env.SHANJI_SYNC_PORT || 8446);
  const rawMaxRev = process.env.SHANJI_SYNC_MAX_REVISIONS;
  const storeOptions = rawMaxRev !== undefined && rawMaxRev !== '' ? { maxRevisions: Number(rawMaxRev) } : {};
  fs.mkdirSync(path.dirname(dbFile), { recursive: true });
  const store = Store.open(dbFile, storeOptions);
  const server = createServer({
    store, token, host, port, log: (m) => console.error(`[sync] ${m}`),
  });
  server.on('listening', () => console.error(`[sync] listening on ${host}:${port}`));
  server.on('error', (e) => { console.error('[sync] 启动失败:', e.message); process.exit(1); });
  for (const sig of ['SIGINT', 'SIGTERM']) process.on(sig, () => server.close(() => process.exit(0)));
}

// 直接运行本文件时启动服务（被 import 时不启动）
if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch((e) => { console.error('[sync] ', e); process.exit(1); });
}
