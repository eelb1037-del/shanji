import test from 'node:test';
import assert from 'node:assert/strict';
import {
  noteTitle, noteMatches, sortNotes, markdownToHtml, escapeHtml,
} from '../entry/src/main/resources/rawfile/www/core.mjs';

test('标题取首个有效行，空笔记回退到文件名', () => {
  assert.equal(noteTitle('/notes/a.md', '\n##  第一篇 **笔记**\n正文'), '第一篇 笔记');
  assert.equal(noteTitle('/notes/草稿.md', '\n\n'), '草稿');
  assert.equal(noteTitle('/notes/a.md', '- [ ] 待办事项'), '待办事项');
});

test('搜索按空格分词，同时匹配标题和正文', () => {
  assert.equal(noteMatches('麒麟 防御', '/notes/kirin.md', '# 麒麟主动防御\n正文'), true);
  assert.equal(noteMatches('麒麟 防御', '/notes/kirin.md', '# 主动防护\n正文'), false);
  assert.equal(noteMatches('', '/notes/a.md', ''), true);
});

test('置顶优先，其余按修改时间倒序且不修改原数组', () => {
  const notes = [
    { path: 'a.md', mtimeMs: 1 },
    { path: 'b.md', mtimeMs: 3 },
    { path: 'c.md', mtimeMs: 2 },
  ];
  const out = sortNotes(notes, new Set(['a.md']));
  assert.deepEqual(out.map((n) => n.path), ['a.md', 'b.md', 'c.md']);
  assert.deepEqual(notes.map((n) => n.path), ['a.md', 'b.md', 'c.md']);
});

test('v1 排序按稳定 noteId 置顶；file 改变不影响 ID', () => {
  const notes = [
    { id: 'stable-b', path: '/notes/改名.md', mtimeMs: 1 },
    { id: 'stable-a', path: '/notes/另一篇.md', mtimeMs: 1 },
  ];
  const out = sortNotes(notes, new Set(['stable-b']));
  assert.deepEqual(out.map((n) => n.id), ['stable-b', 'stable-a']);
});

test('Markdown 基础元素正确渲染', () => {
  const html = markdownToHtml('## 标题\n\n**粗体** `code`\n\n- [x] 已完成\n- [ ] 待办\n\n```js\nconst a=1;\n```');
  assert.match(html, /<h2>标题<\/h2>/);
  assert.match(html, /<strong>粗体<\/strong>/);
  assert.match(html, /<code>code<\/code>/);
  assert.match(html, /class="task done"/);
  assert.match(html, /const a=1;/);
});

test('Markdown 不执行 HTML / javascript / 危险图片地址', () => {
  const html = markdownToHtml('<script>alert(1)</script>\n\n[坏](javascript:alert(1)) ![x](javascript:alert(1))');
  assert.equal(html.includes('<script>'), false);
  assert.equal(html.includes('javascript:'), false);
  assert.equal(html.includes('<img'), false);
  assert.equal(escapeHtml('<b>&"'), '&lt;b&gt;&amp;&quot;');
});

test('外部链接和本地图片走受控通道', () => {
  const html = markdownToHtml('[网页](https://example.com) ![图](.assets/a.png)', {
    resolveResource: (src) => '/api/local/' + encodeURIComponent('/notes/' + src),
  });
  assert.match(html, /<a href="https:\/\/example.com" data-external="1">网页<\/a>/);
  assert.match(html, /<img src="\/api\/local\/[^\"]+" alt="图"/);
});
