// 闪记 HAP 的纯逻辑：标题、搜索、排序与安全 Markdown 渲染。无 DOM / 无网络依赖。

export function escapeHtml(value) {
  return String(value ?? '').replace(/[&<>"']/g, (ch) => ({
    '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
  })[ch]);
}

export function baseName(path) {
  const parts = String(path || '').replace(/\\/g, '/').split('/');
  return parts[parts.length - 1] || '';
}

export function noteTitle(path, content) {
  const fallback = baseName(path).replace(/\.(txt|md|markdown|mdown|mkd|mdx)$/i, '') || '未命名笔记';
  const lines = String(content || '').split(/\r?\n/);
  for (let line of lines) {
    line = line.trim();
    if (!line || line === '---') continue;
    line = line.replace(/^#{1,6}\s+/, '').replace(/^>\s?/, '').replace(/^[-*+]\s+/, '');
    line = line.replace(/^\d+\.\s+/, '').replace(/^\[[ xX]\]\s+/, '');
    line = line.replace(/[*_~`]+/g, '').trim();
    if (line) return line.slice(0, 80);
  }
  return fallback;
}

export function noteSnippet(content) {
  const lines = String(content || '').split(/\r?\n/).map((s) => s.trim()).filter((s) => s && s !== '---');
  const text = lines.slice(1, 4).join(' ').replace(/[`*_~#>\[\]]/g, '').replace(/!\([^)]*\)/g, '');
  return text.slice(0, 90);
}

export function noteMatches(query, path, content) {
  const haystack = `${baseName(path)}\n${content || ''}`.toLowerCase();
  return String(query || '').trim().toLowerCase().split(/\s+/).filter(Boolean).every((term) => haystack.includes(term));
}

export function sortNotes(notes, pinnedIds) {
  const pins = pinnedIds instanceof Set ? pinnedIds : new Set(pinnedIds || []);
  const identity = (note) => String(note.id || note.path || '');
  const pinned = (note) => pins.has(identity(note)) || (!note.id && pins.has(note.path));
  return [...notes].sort((a, b) => {
    const pa = pinned(a) ? 1 : 0;
    const pb = pinned(b) ? 1 : 0;
    if (pa !== pb) return pb - pa;
    if ((b.mtimeMs || 0) !== (a.mtimeMs || 0)) return (b.mtimeMs || 0) - (a.mtimeMs || 0);
    const aId = identity(a), bId = identity(b);
    return aId < bId ? -1 : (aId > bId ? 1 : 0);
  });
}

function inlineMarkup(text, options) {
  let out = escapeHtml(text);
  // 图片先于普通链接处理。只允许明确的安全资源；相对资源交给宿主解析为 /api/local/。
  out = out.replace(/!\[([^\]]*)\]\(([^)]+)\)/g, (all, alt, rawUrl) => {
    const url = safeResourceUrl(rawUrl, options);
    return url ? `<img src="${escapeHtml(url)}" alt="${alt}" loading="lazy">` : alt;
  });
  out = out.replace(/\[([^\]]+)\]\(([^)]+)\)/g, (all, label, rawUrl) => {
    const url = String(rawUrl || '').trim();
    if (/^(https?:\/\/|mailto:)/i.test(url)) {
      return `<a href="${escapeHtml(url)}" data-external="1">${label}</a>`;
    }
    return label;
  });
  out = out.replace(/`([^`\n]+)`/g, '<code>$1</code>');
  out = out.replace(/\*\*([^*\n]+)\*\*/g, '<strong>$1</strong>');
  out = out.replace(/__([^_\n]+)__/g, '<em>$1</em>');
  out = out.replace(/~~([^~\n]+)~~/g, '<del>$1</del>');
  return out;
}

function safeResourceUrl(rawUrl, options) {
  const src = String(rawUrl || '').trim();
  if (!src || /^(?:javascript|vbscript|data:text\/html):/i.test(src)) return '';
  if (/^data:image\//i.test(src)) return src;
  if (src.startsWith('/api/local/')) return src;
  if (/^https?:\/\//i.test(src) && options.allowRemoteImages) return src;
  if (/^[a-z][a-z0-9+.-]*:/i.test(src)) return '';
  if (typeof options.resolveResource === 'function') return options.resolveResource(src) || '';
  return '';
}

/** 轻量、安全的 Markdown 渲染：支持标题、粗体、行内代码、链接、图片、列表、待办、引用、围栏代码块。 */
export function markdownToHtml(markdown, options = {}) {
  const lines = String(markdown || '').replace(/\r\n?/g, '\n').split('\n');
  const html = [];
  let paragraph = [];
  let list = null;
  let quote = [];
  let fence = false;
  let code = [];

  const flushParagraph = () => {
    if (!paragraph.length) return;
    html.push(`<p>${paragraph.map((line) => inlineMarkup(line, options)).join('<br>')}</p>`);
    paragraph = [];
  };
  const flushList = () => {
    if (list) { html.push(`</${list}>`); list = null; }
  };
  const flushQuote = () => {
    if (!quote.length) return;
    html.push(`<blockquote>${quote.map((line) => `<p>${inlineMarkup(line, options)}</p>`).join('')}</blockquote>`);
    quote = [];
  };
  const flushBlocks = () => { flushParagraph(); flushList(); flushQuote(); };

  for (const line of lines) {
    const trimmed = line.trim();
    const fenceMatch = /^\s*(`{3,}|~{3,})/.exec(line);
    if (fenceMatch) {
      flushBlocks();
      if (!fence) { fence = true; code = []; }
      else { html.push(`<pre><code>${escapeHtml(code.join('\n'))}</code></pre>`); fence = false; code = []; }
      continue;
    }
    if (fence) { code.push(line); continue; }
    if (!trimmed) { flushBlocks(); continue; }
    if (/^\s*(?:-{3,}|\*{3,}|_{3,})\s*$/.test(line)) { flushBlocks(); html.push('<hr>'); continue; }

    const heading = /^(#{1,4})\s+(.+)$/.exec(trimmed);
    if (heading) {
      flushBlocks();
      const level = heading[1].length;
      html.push(`<h${level}>${inlineMarkup(heading[2], options)}</h${level}>`);
      continue;
    }
    const quoteLine = /^\s*>\s?(.*)$/.exec(line);
    if (quoteLine) { flushParagraph(); flushList(); quote.push(quoteLine[1]); continue; }
    flushQuote();

    const unordered = /^\s*[-*+]\s+(.+)$/.exec(line);
    const ordered = /^\s*\d+\.\s+(.+)$/.exec(line);
    const item = unordered || ordered;
    if (item) {
      flushParagraph();
      const wanted = unordered ? 'ul' : 'ol';
      if (list !== wanted) { flushList(); list = wanted; html.push(`<${list}>`); }
      const task = /^\[([ xX])\]\s+(.+)$/.exec(item[1]);
      if (task) {
        const checked = task[1].toLowerCase() === 'x';
        html.push(`<li class="task${checked ? ' done' : ''}"><input type="checkbox" disabled${checked ? ' checked' : ''}> ${inlineMarkup(task[2], options)}</li>`);
      } else {
        html.push(`<li>${inlineMarkup(item[1], options)}</li>`);
      }
      continue;
    }
    flushList();
    paragraph.push(line);
  }
  if (fence) html.push(`<pre><code>${escapeHtml(code.join('\n'))}</code></pre>`);
  flushBlocks();
  return html.join('\n');
}
