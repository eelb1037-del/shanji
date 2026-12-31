import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';

const root = new URL('../entry/src/main/resources/rawfile/www/', import.meta.url);
const css = fs.readFileSync(new URL('style.css', root), 'utf8');
const html = fs.readFileSync(new URL('index.html', root), 'utf8');

test('hidden 属性不会被 fatal/welcome 的 display:grid 覆盖', () => {
  assert.match(css, /\[hidden\]\s*\{\s*display:\s*none\s*!important;/);
  assert.match(html, /id="fatal" class="fatal" hidden/);
  assert.match(html, /id="welcome" class="welcome"/);
  assert.equal(html.includes('id="file-path"'), false);
});

test('原生文本写入使用临时文件、完整写入、fsync 和原子替换', () => {
  const nativeSource = fs.readFileSync(new URL('../../../ets/bridge/NativeBridge.ets', root), 'utf8');
  const writeBody = nativeSource.split('private writeBytesRaw')[1].split('private copyUriFile')[0];
  assert.match(writeBody, /const tempPath = path \+ '\.tmp-'/);
  assert.match(writeBody, /while \(offset < data\.length\)/);
  assert.match(writeBody, /if \(written <= 0\)/);
  assert.match(writeBody, /fs\.fsyncSync\(file\.fd\)/);
  assert.match(writeBody, /fs\.renameSync\(tempPath, path\)/);
  assert.match(writeBody, /if \(!renamed\)/);
  assert.equal(writeBody.includes('fs.openSync(path,'), false);
});

test('HAP 只自动加载/新建 txt', () => {
  const nativeSource = fs.readFileSync(new URL('../../../ets/bridge/NativeBridge.ets', root), 'utf8');
  const app = fs.readFileSync(new URL('app.mjs', root), 'utf8');
  assert.match(nativeSource, /welcome\.txt/);
  assert.match(app, /note-\$\{Date\.now\(\)\.toString\(36\)\}\.txt/);
  assert.equal(app.includes('note-${Date.now().toString(36)}.md'), false);
});

test('页面引用本地 CSS/JS，不依赖远程资源', () => {
  assert.match(html, /href="\.\/style\.css"/);
  assert.match(html, /type="module" src="\.\/app\.mjs"/);
  assert.equal(/https?:\/\//.test(html.replace(/Content-Security-Policy[\s\S]*?>/, '')), false);
});
