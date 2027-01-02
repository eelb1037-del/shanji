import { common, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { webview } from '@kit.ArkWeb';
import { http } from '@kit.NetworkKit';
import { preferences } from '@kit.ArkData';

const TAG: string = 'ShanjiNative';
const DOMAIN: number = 0x0000;

interface EnvInfo {
  filesDir: string;
  dataDir: string;
  importsDir: string;
  themesDir: string;
  notesDir: string;
  appVersion: string;
}

interface SimpleResult {
  ok: boolean;
  err?: string;
}

interface ReadResult {
  ok: boolean;
  content?: string;
  err?: string;
}

interface HttpResult {
  ok: boolean;
  status: number;
  text: string;
  err?: string;
}

interface TokenResult {
  ok: boolean;
  token?: string;
  err?: string;
}

interface StatResult {
  ok: boolean;
  exists: boolean;
  isDir?: boolean;
  isFile?: boolean;
  size?: number;
  mtimeMs?: number;
  ctimeMs?: number;
  ino?: string;
  dev?: number;
  err?: string;
}

interface DirEntry {
  name: string;
  isDir: boolean;
  isFile: boolean;
  size: number;
  mtimeMs: number;
}

interface ListResult {
  ok: boolean;
  entries: DirEntry[];
  err?: string;
}

interface PathResult {
  ok: boolean;
  path?: string;
  err?: string;
  cancelled?: boolean;
}

interface PendingResult {
  path?: string;
}

interface CopyState {
  files: number;
  bytes: number;
}

class CopyStateImpl implements CopyState {
  files: number = 0;
  bytes: number = 0;
}

let activeController: webview.WebviewController | null = null;

export function setActiveWebController(controller: webview.WebviewController): void {
  activeController = controller;
}

export function clearActiveWebController(controller: webview.WebviewController): void {
  if (activeController === controller) {
    activeController = null;
  }
}

/** 切回前台（EntryAbility.onForeground）时让页面拉一次同步。页面还没加载完就跳过，init 里会自己同步 */
export function notifyWebForeground(): void {
  const controller = activeController;
  if (controller === null) {
    return;
  }
  const js = 'window.__shanjiHapForeground && window.__shanjiHapForeground();';
  controller.runJavaScript(js).catch((err: BusinessError) => {
    hilog.warn(DOMAIN, TAG, 'runJavaScript foreground failed: %{public}s', err.message);
  });
}

function errMessage(err: Object): string {
  if (err instanceof Error && err.message) {
    return err.message;
  }
  const be = err as BusinessError;
  if (be && be.message) {
    return be.message;
  }
  return JSON.stringify(err);
}

export class NativeBridge {
  private ctx: common.UIAbilityContext;
  private filesDir: string;
  private dataDir: string;
  private importsDir: string;
  private themesDir: string;
  private notesDir: string;
  private pendingFile: string;
  private controller: webview.WebviewController | null = null;

  constructor(ctx: common.UIAbilityContext) {
    this.ctx = ctx;
    this.filesDir = this.norm(ctx.filesDir).replace(/\/+$/, '');
    this.dataDir = this.filesDir + '/shanji-data';
    this.importsDir = this.filesDir + '/imports';
    this.themesDir = this.dataDir + '/themes';
    this.notesDir = this.dataDir + '/notes';
    this.pendingFile = this.dataDir + '/pending-open.txt';
    this.ensureDirs();
  }

  setController(controller: webview.WebviewController): void {
    this.controller = controller;
  }

  private norm(p: string): string {
    return String(p || '').replace(/\\/g, '/');
  }

  private encodeUtf8(text: string): Uint8Array {
    if (!text || text.length === 0) {
      return new Uint8Array(0);
    }
    const encoder = new util.TextEncoder();
    return encoder.encodeInto(text);
  }

  private decodeUtf8(bytes: Uint8Array): string {
    const decoder = util.TextDecoder.create('utf-8');
    return decoder.decodeToString(bytes);
  }

  private ensureDirs(): void {
    this.mkdirp(this.dataDir);
    this.mkdirp(this.importsDir);
    this.mkdirp(this.themesDir);
    this.mkdirp(this.notesDir);
  }

  private mkdirp(path: string): void {
    try {
      const st = fs.statSync(path);
      if (st.isDirectory()) {
        return;
      }
    } catch (err) {
      // 不存在时继续创建
    }
    try {
      fs.mkdirSync(path, true);
    } catch (err) {
      // 并发创建等情况忽略；真正失败时后续写入会给出错误
    }
  }

  private parentDir(path: string): string {
    const p = this.norm(path).replace(/\/+$/, '');
    const i = p.lastIndexOf('/');
    return i <= 0 ? '/' : p.substring(0, i);
  }

  private safePath(raw: string): string {
    const p = this.norm(raw);
    if (!p) {
      throw new Error('路径为空');
    }
    const parts = p.split('/');
    const out: string[] = [];
    for (const part of parts) {
      if (!part || part === '.') {
        continue;
      }
      if (part === '..') {
        if (out.length > 0) {
          out.pop();
        }
        continue;
      }
      out.push(part);
    }
    const result = '/' + out.join('/');
    if (result !== this.filesDir && !result.startsWith(this.filesDir + '/')) {
      throw new Error('无权访问应用目录以外的路径');
    }
    return result;
  }

  private readBytesSafe(path: string): ArrayBuffer {
    const p = this.safePath(path);
    const file = fs.openSync(p, fs.OpenMode.READ_ONLY);
    try {
      const st = fs.statSync(file.fd);
      const total = st.size;
      const out = new ArrayBuffer(total);
      const view = new Uint8Array(out);
      let offset = 0;
      while (offset < total) {
        const want = Math.min(65536, total - offset);
        const chunk = new ArrayBuffer(want);
        const n = fs.readSync(file.fd, chunk);
        if (n <= 0) {
          break;
        }
        view.set(new Uint8Array(chunk, 0, n), offset);
        offset += n;
      }
      return offset === total ? out : out.slice(0, offset);
    } finally {
      fs.closeSync(file);
    }
  }

  private readBytesUri(uri: string): ArrayBuffer {
    const file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    try {
      const st = fs.statSync(file.fd);
      const size = st.size;
      if (size > 256 * 1024 * 1024) {
        throw new Error('文件超过 256MB 导入上限');
      }
      const out = new ArrayBuffer(size);
      const view = new Uint8Array(out);
      let offset = 0;
      while (offset < size) {
        const want = Math.min(65536, size - offset);
        const chunk = new ArrayBuffer(want);
        const n = fs.readSync(file.fd, chunk);
        if (n <= 0) {
          break;
        }
        view.set(new Uint8Array(chunk, 0, n), offset);
        offset += n;
      }
      return offset === size ? out : out.slice(0, offset);
    } finally {
      fs.closeSync(file);
    }
  }

  private writeBytesRaw(path: string, bytes: Uint8Array): void {
    this.mkdirp(this.parentDir(path));
    // 先写同目录临时文件，再原子替换；任何一步失败都保留原文件。
    const tempPath = path + '.tmp-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 10);
    let file: fs.File | null = null;
    let renamed = false;
    try {
      file = fs.openSync(tempPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      const data = new Uint8Array(bytes.length);
      data.set(bytes);
      let offset = 0;
      while (offset < data.length) {
        const end = Math.min(offset + 65536, data.length);
        const chunk = data.slice(offset, end);
        const written = fs.writeSync(file.fd, chunk.buffer as ArrayBuffer);
        if (written <= 0) {
          throw new Error('文件写入未完成');
        }
        offset += written;
      }
      fs.fsyncSync(file.fd);
      fs.closeSync(file);
      file = null;
      fs.renameSync(tempPath, path);
      renamed = true;
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file);
        } catch (err) {
          // 保留原始异常
        }
      }
      if (!renamed) {
        try {
          fs.unlinkSync(tempPath);
        } catch (err) {
          // 临时文件可能尚未创建
        }
      }
    }
  }

  private copyUriFile(uri: string, dest: string, state: CopyState): void {
    this.mkdirp(this.parentDir(dest));
    const src = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    let dst: fs.File | null = null;
    try {
      dst = fs.openSync(dest, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      const chunk = new ArrayBuffer(65536);
      while (true) {
        const n = fs.readSync(src.fd, chunk);
        if (n <= 0) {
          break;
        }
        if (state.bytes + n > 512 * 1024 * 1024) {
          throw new Error('导入内容超过 512MB 上限');
        }
        state.bytes += n;
        fs.writeSync(dst.fd, n === chunk.byteLength ? chunk : chunk.slice(0, n));
      }
    } finally {
      if (dst !== null) {
        fs.closeSync(dst);
      }
      fs.closeSync(src);
    }
  }

  private copyUriFolder(uri: string, destDir: string, state: CopyState, depth: number): void {
    if (depth > 10) {
      throw new Error('文件夹层级过深');
    }
    this.mkdirp(destDir);
    const names = fs.listFileSync(uri);
    for (const name of names) {
      if (!name || name.startsWith('.') || name === 'node_modules' || name === '.git') {
        continue;
      }
      if (state.files >= 2000) {
        throw new Error('文件夹内文件过多（上限 2000 个）');
      }
      const childUri = uri.replace(/\/+$/, '') + '/' + encodeURIComponent(name);
      const childDest = destDir + '/' + name;
      let isDir = false;
      try {
        fs.listFileSync(childUri);
        isDir = true;
      } catch (err) {
        isDir = false;
      }
      if (isDir) {
        this.copyUriFolder(childUri, childDest, state, depth + 1);
      } else {
        state.files += 1;
        this.copyUriFile(childUri, childDest, state);
      }
    }
  }

  private uriFileName(uri: string): string {
    let s = uri.split('?')[0].split('#')[0].replace(/\/+$/, '');
    const i = s.lastIndexOf('/');
    let name = i >= 0 ? s.substring(i + 1) : s;
    try {
      name = decodeURIComponent(name);
    } catch (err) {
      // 保留原始名称
    }
    name = name.replace(/[\/\\\0]/g, '_').replace(/^\.+/, '_');
    return name || 'document';
  }

  private batchDir(prefix: string): string {
    const rand = Math.floor(Math.random() * 1679616).toString(36);
    const dir = this.importsDir + '/' + prefix + '-' + Date.now().toString(36) + '-' + rand;
    this.mkdirp(dir);
    return dir;
  }

  private importFileUri(uri: string, prefix: string): string {
    const name = this.uriFileName(uri);
    const dest = this.batchDir(prefix) + '/' + name;
    const state = new CopyStateImpl();
    this.copyUriFile(uri, dest, state);
    state.files = 1;
    return dest;
  }

  private importFolderUri(uri: string): string {
    const name = this.uriFileName(uri);
    const dest = this.batchDir('folder') + '/' + name;
    const state = new CopyStateImpl();
    this.copyUriFolder(uri, dest, state, 0);
    return dest;
  }

  private readPending(): string {
    try {
      const st = fs.statSync(this.pendingFile);
      if (!st.isFile() || st.size <= 0) {
        return '';
      }
      const bytes = new Uint8Array(this.readBytesRaw(this.pendingFile));
      return this.decodeUtf8(bytes).trim();
    } catch (err) {
      return '';
    }
  }

  private readBytesRaw(path: string): ArrayBuffer {
    const file = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      const st = fs.statSync(file.fd);
      const out = new ArrayBuffer(st.size);
      const view = new Uint8Array(out);
      let offset = 0;
      while (offset < st.size) {
        const want = Math.min(65536, st.size - offset);
        const chunk = new ArrayBuffer(want);
        const n = fs.readSync(file.fd, chunk);
        if (n <= 0) {
          break;
        }
        view.set(new Uint8Array(chunk, 0, n), offset);
        offset += n;
      }
      return offset === st.size ? out : out.slice(0, offset);
    } finally {
      fs.closeSync(file);
    }
  }

  private writePending(path: string): void {
    try {
      const bytes = this.encodeUtf8(path);
      this.writeBytesRaw(this.pendingFile, bytes);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'writePending failed: %{public}s', errMessage(err));
    }
  }

  // ---------- JS Proxy: 环境/文件 ----------
  getEnv(): string {
    try {
      this.ensureDirs();
      const env: EnvInfo = {
        filesDir: this.filesDir,
        dataDir: this.dataDir,
        importsDir: this.importsDir,
        themesDir: this.themesDir,
        notesDir: this.notesDir,
        appVersion: '1.0.0',
      };
      return JSON.stringify(env);
    } catch (err) {
      const r: SimpleResult = { ok: false, err: errMessage(err) };
      return JSON.stringify(r);
    }
  }

  readText(path: string): string {
    try {
      const p = this.safePath(path);
      const bytes = new Uint8Array(this.readBytesSafe(p));
      const r: ReadResult = { ok: true, content: this.decodeUtf8(bytes) };
      return JSON.stringify(r);
    } catch (err) {
      const r: ReadResult = { ok: false, err: errMessage(err) };
      return JSON.stringify(r);
    }
  }

  writeText(path: string, content: string): string {
    try {
      const p = this.safePath(path);
      const bytes = this.encodeUtf8(content);
      this.writeBytesRaw(p, bytes);
      const r: SimpleResult = { ok: true };
      return JSON.stringify(r);
    } catch (err) {
      const r: SimpleResult = { ok: false, err: errMessage(err) };
      return JSON.stringify(r);
    }
  }

  stat(path: string): string {
    try {
      const p = this.safePath(path);
      const st = fs.statSync(p);
      const r: StatResult = {
        ok: true,
        exists: true,
        isDir: st.isDirectory(),
        isFile: st.isFile(),
        size: st.size,
        mtimeMs: st.mtime * 1000,
        ctimeMs: st.ctime * 1000,
        ino: st.ino.toString(),
        dev: 0,
      };
      return JSON.stringify(r);
    } catch (err) {
      const r: StatResult = { ok: true, exists: false };
      return JSON.stringify(r);
    }
  }

  listDir(path: string): string {
    try {
      const p = this.safePath(path);
      const names = fs.listFileSync(p);
      const entries: DirEntry[] = [];
      for (const name of names) {
        try {
          const st = fs.statSync(p.replace(/\/+$/, '') + '/' + name);
          entries.push({
            name: name,
            isDir: st.isDirectory(),
            isFile: st.isFile(),
            size: st.size,
            mtimeMs: st.mtime * 1000,
          });
        } catch (err) {
          // 忽略已消失条目的 stat 失败
        }
      }
      const r: ListResult = { ok: true, entries: entries };
      return JSON.stringify(r);
    } catch (err) {
      const r: ListResult = { ok: false, entries: [], err: errMessage(err) };
      return JSON.stringify(r);
    }
  }

  deleteFile(path: string): string {
    try {
      const p = this.safePath(path);
      fs.unlinkSync(p);
      const r: SimpleResult = { ok: true };
      return JSON.stringify(r);
    } catch (err) {
      const r: SimpleResult = { ok: false, err: errMessage(err) };
      return JSON.stringify(r);
    }
  }

  ensureSample(): string {
    try {
      const dest = this.notesDir + '/welcome.txt';
      const raw = this.ctx.resourceManager.getRawFileContentSync('sample.txt');
      this.writeBytesRaw(dest, raw);
      const r: PathResult = { ok: true, path: dest };
      return JSON.stringify(r);
    } catch (err) {
      const r: PathResult = { ok: false, err: errMessage(err) };
      return JSON.stringify(r);
    }
  }

  private deliverPick(requestId: string, payload: string): void {
    if (this.controller === null) {
      return;
    }
    const js = 'window.__shanjiHapPickResult && window.__shanjiHapPickResult(' +
      JSON.stringify(requestId) + ',' + JSON.stringify(payload) + ');';
    this.controller.runJavaScript(js).catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'deliverPick failed: %{public}s', err.message);
    });
  }

  private emitPickError(requestId: string, message: string): void {
    const r: PathResult = { ok: false, err: message };
    this.deliverPick(requestId, JSON.stringify(r));
  }

  pick(mode: string, requestId: string): string {
    const pickerObj = new picker.DocumentViewPicker(this.ctx);
    const opts = new picker.DocumentSelectOptions();
    opts.maxSelectNumber = 1;
    if (mode === 'folder') {
      opts.selectMode = picker.DocumentSelectMode.FOLDER;
    } else if (mode === 'theme') {
      opts.fileSuffixFilters = ['CSS|.css'];
    } else {
      opts.fileSuffixFilters = ['Text|.txt'];
    }
    pickerObj.select(opts).then((uris: Array<string>) => {
      if (!uris || uris.length === 0) {
        const cancelled: PathResult = { ok: false, cancelled: true };
        this.deliverPick(requestId, JSON.stringify(cancelled));
        return;
      }
      try {
        let dest: string;
        if (mode === 'folder') {
          dest = this.importFolderUri(uris[0]);
        } else {
          dest = this.importFileUri(uris[0], mode === 'theme' ? 'theme' : 'file');
          if (mode === 'theme' && !/\.css$/i.test(dest)) {
            this.emitPickError(requestId, '请选择 .css 主题文件');
            return;
          }
          if (mode !== 'theme' && !/\.txt$/i.test(dest)) {
            this.emitPickError(requestId, '请选择 .txt 文件');
            return;
          }
        }
        const ok: PathResult = { ok: true, path: dest };
        this.deliverPick(requestId, JSON.stringify(ok));
      } catch (err) {
        this.emitPickError(requestId, '选择或导入失败：' + errMessage(err));
      }
    }).catch((err: BusinessError) => {
      this.emitPickError(requestId, '选择或导入失败：' + (err.message || JSON.stringify(err)));
    });
    return '';
  }

  // ---------- 同步：HTTP 与 Token ----------
  // 页面侧不能直接联网（CSP 不开放 connect-src）：所有请求从这里走 NetworkKit，结果用 runJavaScript 回传。
  // 只允许 https://，或（局域网/隧道调试时）私网 IPv4 的 http://。公网明文一律拒绝。
  // 逐段匹配数字并要求下一字符是 . 或 : / 结尾，否则 http://192.168.evil.com 这种主机名也会被放行
  private syncUrlAllowed(url: string): boolean {
    if (/^https:\/\//i.test(url)) return true;
    const m = /^http:\/\/(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?=[/:]|$)/i.exec(url);
    if (!m) return false;
    const a = Number(m[1]); const b = Number(m[2]); const c = Number(m[3]);
    if (a > 255 || b > 255 || c > 255) return false;
    return a === 10 || (a === 192 && b === 168) || (a === 172 && b >= 16 && b <= 31);
  }

  private syncPrefsName(): string {
    return 'shanji-sync';
  }

  /** 读 Token。没有就返回 ok:true, token:'' */
  getSyncToken(): string {
    try {
      const prefs = preferences.getPreferencesSync(this.ctx, { name: this.syncPrefsName() });
      const token = prefs.getSync('server-token', '') as string;
      const r: TokenResult = { ok: true, token: token };
      return JSON.stringify(r);
    } catch (err) {
      const r: TokenResult = { ok: false, err: errMessage(err) };
      return JSON.stringify(r);
    }
  }

  /** 存 Token；空串 = 删除。Token 不进笔记目录、不进 localStorage */
  setSyncToken(token: string): string {
    try {
      const prefs = preferences.getPreferencesSync(this.ctx, { name: this.syncPrefsName() });
      if (token) {
        prefs.putSync('server-token', token);
      } else {
        prefs.deleteSync('server-token');
      }
      // flushSync：flush() 返回的 Promise 没人接，写失败会变成未处理的拒绝；同步写失败则直接抛到这里
      prefs.flushSync();
      const r: SimpleResult = { ok: true };
      return JSON.stringify(r);
    } catch (err) {
      const r: SimpleResult = { ok: false, err: errMessage(err) };
      return JSON.stringify(r);
    }
  }

  /**
   * 发一个请求，立刻返回；完成后调用 window.__shanjiHapSyncHttp(requestId, resultJson)。
   * 没有请求体时页面传空串（不传 null：ArkWeb 的 string 参数拿到 JS null 可能被转成 "null"）。只认 GET / POST。
   */
  httpRequest(requestId: string, method: string, url: string, token: string, body: string): string {
    try {
      if (!requestId) {
        return JSON.stringify({ ok: false, err: 'requestId 不能为空' } as SimpleResult);
      }
      if (!this.syncUrlAllowed(url)) {
        return JSON.stringify({ ok: false, err: '只允许 https://（或局域网 http://）' } as SimpleResult);
      }
      const m = String(method || 'GET').toUpperCase();
      if (m !== 'GET' && m !== 'POST') {
        return JSON.stringify({ ok: false, err: '只支持 GET / POST' } as SimpleResult);
      }
      const header: Record<string, string> = {
        'Authorization': 'Bearer ' + token,
        'Accept': 'application/json'
      };
      // 真机上万一传进来 "null" / "undefined" 这种字符串，也当成没有请求体
      const payload = typeof body === 'string' && body.length > 0 && body !== 'null' && body !== 'undefined' ? body : '';
      const options: http.HttpRequestOptions = {
        method: m === 'GET' ? http.RequestMethod.GET : http.RequestMethod.POST,
        header: header,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 15000,
        readTimeout: 30000
      };
      if (payload) {
        header['Content-Type'] = 'application/json';
        options.extraData = payload;
      }
      const req = http.createHttp();
      req.request(url, options).then((resp: http.HttpResponse) => {
        const r: HttpResult = { ok: true, status: Number(resp.responseCode), text: typeof resp.result === 'string' ? resp.result : JSON.stringify(resp.result) };
        this.deliverSyncHttp(requestId, JSON.stringify(r));
      }).catch((err: BusinessError) => {
        const r: HttpResult = { ok: false, status: 0, text: '', err: errMessage(err) };
        this.deliverSyncHttp(requestId, JSON.stringify(r));
      }).finally(() => {
        req.destroy();
      });
      return JSON.stringify({ ok: true } as SimpleResult);
    } catch (err) {
      return JSON.stringify({ ok: false, err: errMessage(err) } as SimpleResult);
    }
  }

  private deliverSyncHttp(requestId: string, payload: string): void {
    if (this.controller === null) {
      return;
    }
    const js = 'window.__shanjiHapSyncHttp && window.__shanjiHapSyncHttp(' +
      JSON.stringify(requestId) + ',' + JSON.stringify(payload) + ');';
    this.controller.runJavaScript(js).catch((err: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'runJavaScript sync http failed: %{public}s', errMessage(err));
    });
  }

  openExternal(url: string): string {
    try {
      const want: Want = {
        action: 'ohos.want.action.viewData',
        uri: url,
      };
      this.ctx.startAbility(want).catch((err: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'openExternal failed: %{public}s', err.message);
      });
      const r: SimpleResult = { ok: true };
      return JSON.stringify(r);
    } catch (err) {
      const r: SimpleResult = { ok: false, err: errMessage(err) };
      return JSON.stringify(r);
    }
  }

  // ---------- 文件关联 / 打开方式 ----------
  stageIncoming(uri: string, emitNow: boolean): void {
    if (!uri) {
      return;
    }
    try {
      const dest = this.importFileUri(uri, 'incoming');
      if (emitNow && activeController !== null) {
        const js = 'window.__shanjiHapOpenIncoming && window.__shanjiHapOpenIncoming(' + JSON.stringify(dest) + ');';
        activeController.runJavaScript(js).catch((err: BusinessError) => {
          hilog.warn(DOMAIN, TAG, 'runJavaScript open incoming failed: %{public}s', err.message);
          this.writePending(dest);
        });
      } else {
        this.writePending(dest);
      }
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'stageIncoming failed: %{public}s', errMessage(err));
    }
  }

  takeStartupPath(): string {
    try {
      const p = this.readPending();
      if (!p) {
        return '{}';
      }
      try {
        fs.unlinkSync(this.pendingFile);
      } catch (err) {
        // 忽略清理失败
      }
      const r: PendingResult = { path: p };
      return JSON.stringify(r);
    } catch (err) {
      return '{}';
    }
  }

  // ---------- https://appassets.local 本地资源拦截 ----------
  private mimeOf(path: string): string {
    const lower = path.toLowerCase();
    const dot = lower.lastIndexOf('.');
    const ext = dot >= 0 ? lower.substring(dot) : '';
    switch (ext) {
      case '.html': return 'text/html';
      case '.css': return 'text/css';
      case '.js':
      case '.mjs': return 'text/javascript';
      case '.json': return 'application/json';
      case '.webmanifest': return 'application/manifest+json';
      case '.png': return 'image/png';
      case '.jpg':
      case '.jpeg': return 'image/jpeg';
      case '.gif': return 'image/gif';
      case '.svg': return 'image/svg+xml';
      case '.webp': return 'image/webp';
      case '.ico': return 'image/x-icon';
      case '.bmp': return 'image/bmp';
      case '.avif': return 'image/avif';
      case '.woff': return 'font/woff';
      case '.woff2': return 'font/woff2';
      case '.ttf': return 'font/ttf';
      case '.otf': return 'font/otf';
      case '.mp4': return 'video/mp4';
      case '.webm': return 'video/webm';
      case '.mov': return 'video/quicktime';
      case '.mp3': return 'audio/mpeg';
      case '.wav': return 'audio/wav';
      case '.ogg': return 'audio/ogg';
      case '.m4a': return 'audio/mp4';
      case '.pdf': return 'application/pdf';
      case '.txt': return 'text/plain';
      case '.md': return 'text/markdown';
      case '.wasm': return 'application/wasm';
      case '.bcmap': return 'application/octet-stream';
      case '.pfb': return 'application/octet-stream';
      case '.icc': return 'application/octet-stream';
      default: return 'application/octet-stream';
    }
  }

  private isTextMime(mime: string): boolean {
    return mime.startsWith('text/') || mime.includes('json') || mime.includes('javascript') || mime.includes('svg');
  }

  private makeResponse(data: ArrayBuffer, mime: string, code: number): WebResourceResponse {
    const res = new WebResourceResponse();
    res.setResponseCode(code);
    res.setResponseMimeType(mime);
    if (this.isTextMime(mime)) {
      res.setResponseEncoding('utf-8');
    }
    const headers: Array<Header> = [
      { headerKey: 'Cache-Control', headerValue: 'no-cache' },
      { headerKey: 'X-Content-Type-Options', headerValue: 'nosniff' },
    ];
    res.setResponseHeader(headers);
    res.setResponseData(data);
    res.setResponseIsReady(true);
    return res;
  }

  private textResponse(code: number, text: string): WebResourceResponse {
    const bytes = this.encodeUtf8(text);
    return this.makeResponse(bytes.buffer as ArrayBuffer, 'text/plain', code);
  }

  interceptUrl(url: string): WebResourceResponse | null {
    const prefix = 'https://appassets.local/';
    if (!url.startsWith(prefix)) {
      return null;
    }
    try {
      let rest = url.substring(prefix.length);
      const q = rest.indexOf('?');
      if (q >= 0) {
        rest = rest.substring(0, q);
      }
      const h = rest.indexOf('#');
      if (h >= 0) {
        rest = rest.substring(0, h);
      }
      if (!rest) {
        rest = 'index.html';
      }

      if (rest.startsWith('api/local/')) {
        const encoded = rest.substring('api/local/'.length);
        let target = '';
        try {
          target = decodeURIComponent(encoded);
        } catch (err) {
          return this.textResponse(400, 'bad path');
        }
        try {
          const data = this.readBytesSafe(target);
          return this.makeResponse(data, this.mimeOf(target), 200);
        } catch (err) {
          return this.textResponse(404, 'not found');
        }
      }

      if (rest.startsWith('api/themes/')) {
        const encoded = rest.substring('api/themes/'.length);
        let name = '';
        try {
          name = decodeURIComponent(encoded);
        } catch (err) {
          return this.textResponse(400, 'bad theme');
        }
        if (!name || name.includes('/') || name.includes('\\') || name.includes('..')) {
          return this.textResponse(400, 'bad theme');
        }
        try {
          const data = this.readBytesSafe(this.themesDir + '/' + name);
          return this.makeResponse(data, 'text/css', 200);
        } catch (err) {
          return this.textResponse(404, 'not found');
        }
      }

      let rel = '';
      try {
        rel = decodeURIComponent(rest);
      } catch (err) {
        return this.textResponse(400, 'bad path');
      }
      if (rel.includes('\0')) {
        return this.textResponse(400, 'bad path');
      }
      const segments = rel.split('/');
      for (const seg of segments) {
        if (seg === '..') {
          return this.textResponse(403, 'forbidden');
        }
      }
      if (rel === 'favicon.ico') {
        rel = 'icons/icon-192.png';
      }
      const raw = this.ctx.resourceManager.getRawFileContentSync('www/' + rel);
      const copy = new Uint8Array(raw.length);
      copy.set(raw);
      return this.makeResponse(copy.buffer as ArrayBuffer, this.mimeOf(rel), 200);
    } catch (err) {
      hilog.error(DOMAIN, TAG, 'interceptUrl failed %{public}s: %{public}s', url, errMessage(err));
      return this.textResponse(404, 'not found');
    }
  }
}
