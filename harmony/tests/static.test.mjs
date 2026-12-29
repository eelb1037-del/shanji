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
});

test('页面引用本地 CSS/JS，不依赖远程资源', () => {
  assert.match(html, /href="\.\/style\.css"/);
  assert.match(html, /type="module" src="\.\/app\.mjs"/);
  assert.equal(/https?:\/\//.test(html.replace(/Content-Security-Policy[\s\S]*?>/, '')), false);
});
