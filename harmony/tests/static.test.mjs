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

test('原生空文件写入不调用 0 字节 writeSync，HAP 只自动加载/新建 txt', () => {
  const nativeSource = fs.readFileSync(new URL('../../../ets/bridge/NativeBridge.ets', root), 'utf8');
  const app = fs.readFileSync(new URL('app.mjs', root), 'utf8');
  assert.match(nativeSource, /if \(!text \|\| text\.length === 0\)/);
  assert.match(nativeSource, /if \(bytes\.length > 0\)/);
  assert.match(nativeSource, /welcome\.txt/);
  assert.match(app, /note-\$\{Date\.now\(\)\.toString\(36\)\}\.txt/);
  assert.equal(app.includes('note-${Date.now().toString(36)}.md'), false);
});

test('页面引用本地 CSS/JS，不依赖远程资源', () => {
  assert.match(html, /href="\.\/style\.css"/);
  assert.match(html, /type="module" src="\.\/app\.mjs"/);
  assert.equal(/https?:\/\//.test(html.replace(/Content-Security-Policy[\s\S]*?>/, '')), false);
});
