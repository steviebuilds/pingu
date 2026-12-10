import { createHash } from 'node:crypto';

const ESCAPES = { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' };
export const escapeHtml = (text) => String(text).replace(/[&<>"']/g, (ch) => ESCAPES[ch]);

const SCHEMES = new Set(['http:', 'https:', 'mailto:']);

/** The URL to put in an href, or null: absolute http, https or mailto only (no relative, javascript:, data: …). */
export function safeHref(raw) {
  const value = String(raw ?? '').trim();
  if (!value || value.length > 2048 || /[\s\0-\x1f\x7f<>"'`\\]/.test(value)) return null;
  let url;
  try {
    url = new URL(value);
  } catch {
    return null;
  }
  if (!SCHEMES.has(url.protocol)) return null;
  if (url.protocol !== 'mailto:' && !url.hostname) return null;
  return url.href;
}

const PUNCT = /[!"#$%&'()*+,\-./:;<=>?@[\\\]^_`{|}~]/;
const WORD = /[\p{L}\p{N}]/u;

const LOOKAHEAD = 200;

function findRun(text, run, from) {
  const limit = Math.min(text.length - run.length, from + LOOKAHEAD);
  for (let i = from; i <= limit; i++) if (text.startsWith(run, i) && text[i + run.length] !== '`' && text[i - 1] !== '`') return i;
  return -1;
}

function findClose(text, from, delim) {
  const limit = Math.min(text.length - delim.length, from + LOOKAHEAD);
  for (let i = from; i <= limit; i++) {
    if (text[i] === '\\') {
      i++;
      continue;
    }
    if (text[i] === '`') {
      const run = /^`+/.exec(text.slice(i, i + 64))[0];
      const end = findRun(text, run, i + run.length);
      if (end > 0) i = end + run.length - 1;
      continue;
    }
    if (text.startsWith(delim, i) && !/\s/.test(text[i - 1] ?? ' ')) {
      if (delim[0] === '_' && WORD.test(text[i + delim.length] ?? '')) continue;
      if (delim.length === 1 && text[i + 1] === delim) {
        i++;
        continue;
      }
      return i;
    }
  }
  return -1;
}

function bracketEnd(text, open) {
  let depth = 0;
  const limit = Math.min(text.length, open + LOOKAHEAD);
  for (let i = open; i < limit; i++) {
    if (text[i] === '\\') i++;
    else if (text[i] === '[') depth++;
    else if (text[i] === ']' && --depth === 0) return i;
  }
  return -1;
}

function parenEnd(text, open) {
  let depth = 0;
  const limit = Math.min(text.length, open + LOOKAHEAD);
  for (let i = open; i < limit; i++) {
    if (text[i] === '\\') i++;
    else if (text[i] === '(') depth++;
    else if (text[i] === ')' && --depth === 0) return i;
    else if (text[i] === '\n') return -1;
  }
  return -1;
}

const destination = (inside) => {
  const trimmed = inside.trim();
  const angled = /^<([^<>\n]*)>/.exec(trimmed);
  if (angled) return angled[1];
  return trimmed.split(/\s+/)[0] ?? '';
};

const plain = (text) => text.replace(/\\([!"#$%&'()*+,\-./:;<=>?@[\\\]^_`{|}~])/g, '$1');

/** Inline Markdown to HTML. Every text run is escaped; links only to safeHref URLs; images become their alt text. */
export function renderInline(text, { links = true } = {}) {
  let out = '';
  let i = 0;
  while (i < text.length) {
    const ch = text[i];
    const rest = '<hH*_~ '.includes(ch) ? text.slice(i, i + LOOKAHEAD * 2) : '';
    if (ch === '\\' && PUNCT.test(text[i + 1] ?? '')) {
      out += escapeHtml(text[i + 1]);
      i += 2;
      continue;
    }
    if (ch === '\\' && text[i + 1] === '\n') {
      out += '<br>\n';
      i += 2;
      continue;
    }
    if (ch === '`') {
      const run = /^`+/.exec(text.slice(i, i + 64))[0];
      const end = findRun(text, run, i + run.length);
      if (end > 0) {
        let code = text.slice(i + run.length, end).replace(/\n/g, ' ');
        if (/^ .* $/.test(code) && code.trim()) code = code.slice(1, -1);
        out += `<code>${escapeHtml(code)}</code>`;
        i = end + run.length;
        continue;
      }
      out += escapeHtml(run);
      i += run.length;
      continue;
    }
    if (ch === '!' && text[i + 1] === '[') {
      const close = bracketEnd(text, i + 1);
      if (close > 0 && text[close + 1] === '(') {
        const end = parenEnd(text, close + 1);
        if (end > 0) {
          const alt = plain(text.slice(i + 2, close)).trim();
          out += `<span class="img">[${escapeHtml(alt ? `Image: ${alt}` : 'Image')}]</span>`;
          i = end + 1;
          continue;
        }
      }
    }
    if (ch === '[' && links) {
      const close = bracketEnd(text, i);
      if (close > 0 && text[close + 1] === '(') {
        const end = parenEnd(text, close + 1);
        if (end > 0) {
          const label = renderInline(text.slice(i + 1, close), { links: false });
          const href = safeHref(plain(destination(text.slice(close + 2, end))));
          out += href ? `<a href="${escapeHtml(href)}" rel="noopener noreferrer nofollow">${label}</a>` : label;
          i = end + 1;
          continue;
        }
      }
    }
    if (ch === '<') {
      const auto = /^<([a-zA-Z][a-zA-Z0-9+.-]{1,31}:[^\s<>]*)>/.exec(rest) ?? /^<([^\s<>@]+@[^\s<>@]+\.[^\s<>@]+)>/.exec(rest);
      if (auto) {
        const target = auto[1].includes(':') ? auto[1] : `mailto:${auto[1]}`;
        const href = links ? safeHref(target) : null;
        out += href ? `<a href="${escapeHtml(href)}" rel="noopener noreferrer nofollow">${escapeHtml(auto[1])}</a>` : escapeHtml(auto[0]);
        i += auto[0].length;
        continue;
      }
    }
    if (links && (ch === 'h' || ch === 'H') && !WORD.test(text[i - 1] ?? '')) {
      const bare = /^https?:\/\/[^\s<>"'`]+/i.exec(rest);
      if (bare) {
        let url = bare[0].replace(/[.,:;!?*_~]+$/, '');
        if (url.endsWith(')') && (url.match(/\(/g) ?? []).length < (url.match(/\)/g) ?? []).length) url = url.slice(0, -1);
        const href = safeHref(url);
        if (href) {
          out += `<a href="${escapeHtml(href)}" rel="noopener noreferrer nofollow">${escapeHtml(url)}</a>`;
          i += url.length;
          continue;
        }
      }
    }
    const delim = ['**', '__', '~~', '*', '_'].find((d) => rest.startsWith(d));
    if (delim && !/\s/.test(text[i + delim.length] ?? ' ') && !(delim[0] === '_' && WORD.test(text[i - 1] ?? ''))) {
      const end = findClose(text, i + delim.length, delim);
      if (end > i + delim.length) {
        const tag = delim === '~~' ? 'del' : delim.length === 2 ? 'strong' : 'em';
        out += `<${tag}>${renderInline(text.slice(i + delim.length, end), { links })}</${tag}>`;
        i = end + delim.length;
        continue;
      }
    }
    if (ch === ' ' && /^ {2,}\n/.test(rest)) {
      out += '<br>\n';
      i += /^ +\n/.exec(rest)[0].length;
      continue;
    }
    out += escapeHtml(ch);
    i++;
  }
  return out;
}

const FENCE = /^ {0,3}(`{3,}|~{3,})(.*)$/;
const HEADING = /^ {0,3}(#{1,6})(?:[ \t]+(.*?))?(?:[ \t]+#+)?[ \t]*$/;
const RULE = /^ {0,3}([-*_])(?:[ \t]*\1){2,}[ \t]*$/;
const QUOTE = /^ {0,3}> ?(.*)$/;
const ITEM = /^( {0,12})([-*+]|\d{1,9}[.)])([ \t]+(.*))?$/;
const TABLE_DELIM = /^ {0,3}\|?[ \t]*:?-+:?[ \t]*(\|[ \t]*:?-+:?[ \t]*)*\|?[ \t]*$/;

const cells = (line) => {
  let row = line.trim();
  if (row.startsWith('|')) row = row.slice(1);
  if (row.endsWith('|') && !row.endsWith('\\|')) row = row.slice(0, -1);
  const out = [];
  let cell = '';
  for (let i = 0; i < row.length; i++) {
    if (row[i] === '\\' && row[i + 1] === '|') {
      cell += '|';
      i++;
    } else if (row[i] === '|') {
      out.push(cell.trim());
      cell = '';
    } else cell += row[i];
  }
  out.push(cell.trim());
  return out;
};

const startsBlock = (line, next) =>
  FENCE.test(line) || HEADING.test(line) || RULE.test(line) || QUOTE.test(line) || ITEM.test(line) || (line.includes('|') && TABLE_DELIM.test(next ?? ''));

function renderList(lines, depth) {
  const first = ITEM.exec(lines[0]);
  const ordered = /\d/.test(first[2]);
  const baseIndent = first[1].length;
  const items = [];
  let current = null;
  let loose = false;
  let blankBefore = false;
  for (const line of lines) {
    const m = ITEM.exec(line);
    if (m && m[1].length <= baseIndent + 1 && /\d/.test(m[2]) === ordered) {
      if (current && blankBefore) loose = true;
      current = { indent: m[1].length + m[2].length + 1, lines: [m[4] ?? ''], start: ordered ? Number.parseInt(m[2], 10) : null };
      items.push(current);
      blankBefore = false;
    } else if (!line.trim()) {
      current.lines.push('');
      blankBefore = true;
    } else {
      const strip = Math.min(current.indent, /^ */.exec(line)[0].length);
      current.lines.push(line.slice(strip));
      if (blankBefore && !ITEM.test(line.slice(strip))) loose = true;
      blankBefore = false;
    }
  }
  const tag = ordered ? 'ol' : 'ul';
  const start = ordered && items[0].start !== 1 ? ` start="${items[0].start}"` : '';
  const body = items
    .map((item) => {
      while (item.lines.length && !item.lines.at(-1).trim()) item.lines.pop();
      let text = item.lines.join('\n');
      let box = '';
      const task = /^\[([ xX])\][ \t]+/.exec(text);
      if (task) {
        box = `<input type="checkbox" disabled${task[1] === ' ' ? '' : ' checked'}> `;
        text = text.slice(task[0].length);
      }
      const inner = renderBlocks(text.split('\n'), depth + 1);
      const tight = !loose ? inner.replace(/^<p>([\s\S]*?)<\/p>(?=\n|$)/, '$1') : inner;
      return `<li${task ? ' class="task"' : ''}>${box}${tight.trim()}</li>`;
    })
    .join('\n');
  return `<${tag}${start}>\n${body}\n</${tag}>`;
}

function renderBlocks(lines, depth = 0) {
  if (depth > 12) return `<p>${escapeHtml(lines.join('\n'))}</p>`;
  const out = [];
  let i = 0;
  while (i < lines.length) {
    const line = lines[i];
    if (!line.trim()) {
      i++;
      continue;
    }
    const fence = FENCE.exec(line);
    if (fence && !(fence[1][0] === '`' && fence[2].includes('`'))) {
      const mark = fence[1];
      const body = [];
      i++;
      while (i < lines.length && !new RegExp(`^ {0,3}${mark[0] === '`' ? '`' : '~'}{${mark.length},}[ \\t]*$`).test(lines[i])) body.push(lines[i++]);
      i++;
      out.push(`<pre><code>${escapeHtml(body.join('\n'))}</code></pre>`);
      continue;
    }
    const heading = HEADING.exec(line);
    if (heading) {
      const level = heading[1].length;
      out.push(`<h${level}>${renderInline(heading[2] ?? '')}</h${level}>`);
      i++;
      continue;
    }
    if (RULE.test(line)) {
      out.push('<hr>');
      i++;
      continue;
    }
    if (QUOTE.test(line)) {
      const body = [];
      while (i < lines.length && lines[i].trim() && (QUOTE.test(lines[i]) || !startsBlock(lines[i], lines[i + 1]))) {
        const q = QUOTE.exec(lines[i]);
        body.push(q ? q[1] : lines[i]);
        i++;
      }
      out.push(`<blockquote>\n${renderBlocks(body, depth + 1)}\n</blockquote>`);
      continue;
    }
    if (ITEM.test(line)) {
      const block = [line];
      const indent = ITEM.exec(line)[1].length;
      const ordered = /\d/.test(ITEM.exec(line)[2]);
      const sibling = (l) => {
        const m = ITEM.exec(l);
        return Boolean(m) && m[1].length <= indent + 1 && /\d/.test(m[2]) === ordered;
      };
      const foreign = (l) => {
        const m = ITEM.exec(l);
        return Boolean(m) && m[1].length <= indent + 1 && /\d/.test(m[2]) !== ordered;
      };
      i++;
      while (i < lines.length) {
        const next = lines[i];
        if (!next.trim()) {
          const after = lines.slice(i + 1).find((l) => l.trim());
          if (after === undefined || !((/^\s/.test(after) && !foreign(after)) || sibling(after))) break;
          block.push(next);
          i++;
          continue;
        }
        if (foreign(next)) break;
        const item = ITEM.exec(next);
        if (item || /^\s/.test(next) || !startsBlock(next, lines[i + 1])) {
          if (!item && !/^\s/.test(next) && !block.at(-1).trim()) break;
          block.push(next);
          i++;
          continue;
        }
        break;
      }
      out.push(renderList(block, depth));
      continue;
    }
    if (line.includes('|') && TABLE_DELIM.test(lines[i + 1] ?? '')) {
      const head = cells(line);
      const aligns = cells(lines[i + 1]).map((c) => (c.startsWith(':') && c.endsWith(':') ? 'center' : c.endsWith(':') ? 'right' : c.startsWith(':') ? 'left' : ''));
      i += 2;
      const rows = [];
      while (i < lines.length && lines[i].trim() && lines[i].includes('|')) rows.push(cells(lines[i++]));
      const cell = (tag, text, n) => `<${tag}${aligns[n] ? ` class="al-${aligns[n]}"` : ''}>${renderInline(text ?? '')}</${tag}>`;
      out.push(
        `<div class="table"><table>\n<thead><tr>${head.map((c, n) => cell('th', c, n)).join('')}</tr></thead>\n<tbody>\n${rows
          .map((r) => `<tr>${head.map((_, n) => cell('td', r[n], n)).join('')}</tr>`)
          .join('\n')}\n</tbody></table></div>`,
      );
      continue;
    }
    const para = [];
    while (i < lines.length && lines[i].trim() && (!para.length || !startsBlock(lines[i], lines[i + 1]))) para.push(lines[i++]);
    out.push(`<p>${renderInline(para.map((l) => l.replace(/^[ \t]+/, '')).join('\n').replace(/[ \t]+$/, ''))}</p>`);
  }
  return out.join('\n');
}

/** Markdown to an HTML fragment. Raw HTML is shown as text; see renderInline for links and images. */
export function renderMarkdown(markdown) {
  const text = String(markdown ?? '').replace(/\r\n?/g, '\n').replace(/\t/g, '    ');
  return renderBlocks(text.split('\n'));
}

const CSS = `:root{color-scheme:light dark;--bg:#fff;--fg:#1d1d1f;--muted:#6e6e73;--line:#e3e3e8;--code:#f4f4f7;--link:#0a66d8;--quote:#c9c9d1}
@media (prefers-color-scheme:dark){:root{--bg:#141416;--fg:#ececf0;--muted:#9a9aa3;--line:#2c2c31;--code:#1e1e22;--link:#6cb2ff;--quote:#45454d}}
*{box-sizing:border-box}html{-webkit-text-size-adjust:100%}
body{margin:0;background:var(--bg);color:var(--fg);font:17px/1.6 -apple-system,BlinkMacSystemFont,"Segoe UI",system-ui,sans-serif;overflow-wrap:anywhere}
main{max-width:46rem;margin:0 auto;padding:40px 20px 72px}
header{border-bottom:1px solid var(--line);margin-bottom:28px;padding-bottom:16px}
.title{font-size:2rem;line-height:1.2;margin:0 0 6px;letter-spacing:-.01em}.meta{margin:0;color:var(--muted);font-size:.9rem}
article h1{font-size:1.6rem}article h2{font-size:1.35rem}article h3{font-size:1.15rem}article h4,article h5,article h6{font-size:1rem}
article h1,article h2,article h3,article h4,article h5,article h6{line-height:1.3;margin:1.6em 0 .5em}
article>:first-child{margin-top:0}p,ul,ol,blockquote,pre,.table{margin:0 0 1em}
a{color:var(--link)}code{font:.88em/1.5 ui-monospace,SFMono-Regular,Menlo,monospace;background:var(--code);border-radius:4px;padding:.1em .3em}
pre{background:var(--code);border-radius:8px;padding:12px 14px;overflow-x:auto}pre code{background:none;padding:0;font-size:.85em}
blockquote{border-left:3px solid var(--quote);margin-left:0;padding-left:14px;color:var(--muted)}
ul,ol{padding-left:1.5em}li+li{margin-top:.2em}li.task{list-style:none;margin-left:-1.3em}li.task input{margin:0 .4em 0 0}
hr{border:0;border-top:1px solid var(--line);margin:2em 0}
.table{overflow-x:auto}table{border-collapse:collapse;min-width:50%}th,td{border:1px solid var(--line);padding:6px 10px;vertical-align:top}th{background:var(--code);text-align:left}
.img{color:var(--muted);font-style:italic}pre.plain{white-space:pre-wrap;background:none;padding:0;font:15px/1.6 ui-monospace,SFMono-Regular,Menlo,monospace}.al-left{text-align:left}.al-center{text-align:center}.al-right{text-align:right}
@media (max-width:600px){body{font-size:16px}main{padding:24px 16px 56px}.title{font-size:1.6rem}}`;

export const PAGE_STYLE_HASH = `sha256-${createHash('sha256').update(CSS).digest('base64')}`;
export const PAGE_CSP = `default-src 'none'; style-src '${PAGE_STYLE_HASH}'; img-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'`;

/** The whole share page for one document: title, "Updated <date>", the rendered content. No script, no external requests. */
export function documentPage({ title, markdown, updated, plain = false }) {
  return `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="referrer" content="no-referrer"><meta name="robots" content="noindex,nofollow"><title>${escapeHtml(title)}</title><style>${CSS}</style></head>
<body><main><header><h1 class="title">${escapeHtml(title)}</h1><p class="meta">Updated ${escapeHtml(updated)}</p></header>
<article>
${plain ? `<pre class="plain">${escapeHtml(markdown)}</pre>` : renderMarkdown(markdown)}
</article></main></body></html>
`;
}
