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

test('HAP 清单与 ID 置顶走原生原子写，不再向 localStorage 写路径', () => {
  const app = fs.readFileSync(new URL('app.mjs', root), 'utf8');
  assert.match(app, /writeText', notePath\(MANIFEST_FILE\)/);
  assert.match(app, /writeText', notePath\(PINS_FILE\)/);
  // 置顶按完整清单（vault.records）判断，不按当前平台加载的 notes：否则共享库里 macOS 笔记的置顶会被删掉
  assert.match(app, /migrateLegacyPins\(state\.legacyPins, notes, state\.notesDir, vault\.records\)/);
  assert.match(app, /migrateLegacyPins\(readOptionalText\(notePath\(PINS_FILE\)\), notes, state\.notesDir, vault\.records\)/);
  assert.match(app, /serializePins\(nextPins, state\.notes, state\.vault\.records\)/);
  assert.match(app, /state\.config\.lastSelectedNoteId = note\.id/);
  assert.equal(app.includes('localStorage.setItem(PINS_KEY'), false);
  assert.equal(app.includes('state.pins.add(path)'), false);
});

test('macOS 重命名保持 noteId，应用和测试均编译 VaultFormat', () => {
  const repo = new URL('../../../../../../../', root);
  const noteStore = fs.readFileSync(new URL('NoteStore.swift', repo), 'utf8');
  const sources = fs.readFileSync(new URL('swift-config.sh', repo), 'utf8');
  const testScript = fs.readFileSync(new URL('test.sh', repo), 'utf8');
  assert.equal(noteStore.includes('notes[idx].id ='), false);
  assert.equal(noteStore.includes('historyFolder.appendingPathComponent(target'), false);
  assert.match(noteStore, /writeMetadataAtomically\(data, to: manifestURL\)/);
  assert.match(noteStore, /try data\.write\(to: url, options: \.atomic\)/);
  assert.match(sources, /SHANJI_APP_SOURCES="VaultFormat\.swift NoteStore\.swift/);
  assert.match(testScript, /VaultFormat\.swift NoteStore\.swift/);
});

test('页面引用本地 CSS/JS，不依赖远程资源', () => {
  assert.match(html, /href="\.\/style\.css"/);
  assert.match(html, /type="module" src="\.\/app\.mjs"/);
  assert.equal(/https?:\/\//.test(html.replace(/Content-Security-Policy[\s\S]*?>/, '')), false);
});
