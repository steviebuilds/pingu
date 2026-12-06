import { Node } from '@tiptap/core';
import StarterKit from '@tiptap/starter-kit';
import Code from '@tiptap/extension-code';
import CodeBlock from '@tiptap/extension-code-block';
import Blockquote from '@tiptap/extension-blockquote';
import Heading from '@tiptap/extension-heading';
import Paragraph from '@tiptap/extension-paragraph';
import { BulletList, OrderedList, ListItem } from '@tiptap/extension-list';
import Link from '@tiptap/extension-link';
import TaskList from '@tiptap/extension-task-list';
import TaskItem from '@tiptap/extension-task-item';
import { Table, TableRow, TableHeader, TableCell } from '@tiptap/extension-table';
import { Markdown } from '@tiptap/markdown';

const ASCII_PUNCTUATION = /[!-/:-@[-`{-~]/;
const WHITESPACE = /\s/;
const CODE_TYPES = new Set(['code', 'codeBlock']);

const TIER_NONE = 1;
const TIER_FLANKING = 2;
const TIER_FULL = 3;

function alignMarker(align) {
  if (align === 'left') return ':---';
  if (align === 'right') return '---:';
  if (align === 'center') return ':---:';
  return '---';
}

function renderCell(cell, h) {
  const blocks = Array.isArray(cell.content) ? cell.content : [];
  const text = blocks.map((block) => h.renderChildren(block)).join('<br>');
  return text.replace(/[ \t]*\r?\n[ \t]*/g, '<br>').replace(/\\.|\|/g, (m) => (m === '|' ? '\\|' : m)).trim();
}

function tableShape(columns, aligns) {
  return `${columns}:${aligns.join(',')}`;
}

function renderTable(node, h) {
  const rows = (node.content || []).map((row) => (row.content || []).map((cell) => ({
    text: renderCell(cell, h),
    header: cell.type === 'tableHeader',
    align: cell.attrs?.align ?? null,
  })));
  const columns = rows.reduce((max, row) => Math.max(max, row.length), 0);
  if (columns === 0) return '';
  const line = (cells) => `| ${Array.from({ length: columns }, (_, i) => cells[i] ?? '').join(' | ')} |`;
  const hasHeader = rows[0].some((cell) => cell.header);
  const header = hasHeader ? rows[0] : [];
  const aligns = Array.from({ length: columns }, (_, i) => rows.find((row) => row[i]?.align)?.[i]?.align ?? null);
  const original = (index) => renderContext.row?.(node.content[index]);
  const known = (node.content || []).map((row, i) => original(i));
  const bodyLines = known.map((text, i) => text ?? line(rows[i].map((cell) => cell.text)) + (renderContext.extraCells?.(node.content, i) ?? ''));
  return [
    hasHeader ? bodyLines[0] : line([]),
    renderContext.delimiter?.(tableShape(columns, aligns)) ?? line(aligns.map(alignMarker)),
    ...(hasHeader ? bodyLines.slice(1) : bodyLines),
  ].join('\n');
}

const PinguParagraph = Paragraph.extend({
  parseMarkdown: (token, helpers) => {
    const tokens = token.tokens || [];
    if (tokens.length === 1 && tokens[0].type === 'image') return helpers.createNode('paragraph', undefined, helpers.parseInline(tokens));
    return Paragraph.config.parseMarkdown(token, helpers);
  },
});

const PinguCodeBlock = CodeBlock.extend({
  parseMarkdown: (token, helpers) => {
    const raw = String(token.raw ?? '');
    if (!/^ {0,3}(`{3,}|~{3,})/.test(raw) && token.codeBlockStyle !== 'indented') return [];
    return helpers.createNode('codeBlock', { language: token.lang || null }, token.text ? [helpers.createTextNode(token.text)] : []);
  },
  renderMarkdown: (node) => {
    const text = (node.content || []).map((child) => child.text ?? '').join('');
    const longest = Math.max(0, ...(text.match(/`+/g) || []).map((run) => run.length));
    const fence = '`'.repeat(Math.max(3, longest + 1));
    return `${fence}${node.attrs?.language || ''}\n${text}\n${fence}`;
  },
});

const PinguTable = Table.extend({
  renderMarkdown: (node, h) => renderTable(node, h),
});

const renderContext = { render: null, row: null, extraCells: null, delimiter: null, item: null, quote: null, angled: null, refs: null };

const looseAware = (list) => list.extend({
  markdownTokenizer: null,
  addAttributes() {
    return { ...this.parent?.(), loose: { default: false, rendered: false, keepOnSplit: true } };
  },
  parseMarkdown: (token, helpers) => {
    const result = list.config.parseMarkdown({ ...token, items: undefined }, helpers);
    if (result && !Array.isArray(result)) result.content = token.items ? helpers.parseChildren(token.items) : [];
    const loose = token.loose ?? /\n[ \t]*\n/.test((token.raw ?? '').trimEnd());
    if (result && !Array.isArray(result) && loose) result.attrs = { ...result.attrs, loose: true };
    return result;
  },
  renderMarkdown: (node, h, context) => {
    const joiner = node.attrs?.loose ? '\n\n' : '\n';
    if (renderContext.render && node.content) return renderContext.render(node, h, joiner);
    if (!node.attrs?.loose || !node.content) return list.config.renderMarkdown(node, h, context);
    return h.renderChildren(node.content, '\n\n');
  },
});

const PinguTaskList = TaskList.extend({
  renderMarkdown: (node, h, context) => {
    if (renderContext.render && node.content) return renderContext.render(node, h, '\n');
    return TaskList.config.renderMarkdown(node, h, context);
  },
});

const ORDERED_MARKER = String.raw`\d{1,9}[.)]`;
const LIST_MARKER = new RegExp(String.raw`^[ \t]*(${ORDERED_MARKER}|[-*+])(?=[ \t]|$)`);
const MARKER_WITH_SPACE = new RegExp(String.raw`^([ \t]*)(${ORDERED_MARKER}|[-*+])([ \t]+|$)`);
const BARE_MARKER_LINE = new RegExp(String.raw`^([ \t]*(?:${ORDERED_MARKER}|[-*+]))[ \t]+$`);
const INLINE_TYPES = new Set(['text', 'hardBreak', 'markdownInline']);
const SETEXT_UNDERLINE = /\n {0,3}((?:=+|-+)[ \t]*)$/;

function inlineTokens(token, helpers) {
  if (Array.isArray(token.tokens)) return token.tokens;
  const text = String(token.text ?? token.raw ?? '');
  return helpers.tokenizeInline ? helpers.tokenizeInline(text) : [{ type: 'text', raw: text, text }];
}

function parseItemContent(tokens, helpers) {
  const content = [];
  let inline = null;
  let box = null;
  const flush = () => {
    if (inline) content.push({ type: 'paragraph', content: inline });
    inline = null;
  };
  const addInline = (nodes) => {
    if (box !== null) nodes = [{ type: 'text', text: box }, ...nodes];
    box = null;
    inline = [...(inline ?? []), ...nodes];
  };
  for (const token of tokens) {
    if (token.type === 'checkbox') {
      box = String(token.raw ?? '');
      continue;
    }
    if (token.type === 'text') {
      addInline(helpers.parseInline(inlineTokens(token, helpers)));
      flush();
      continue;
    }
    if (box !== null && token.type === 'paragraph') {
      addInline(helpers.parseInline(inlineTokens(token, helpers)));
      flush();
      continue;
    }
    if (box !== null) addInline([]);
    flush();
    for (const node of [helpers.parseChildren([token])].flat()) {
      if (!node?.type) continue;
      if (INLINE_TYPES.has(node.type)) {
        inline = [...(inline ?? []), node];
        continue;
      }
      flush();
      const setext = node.type === 'heading' && token.type === 'heading' ? splitTrailing(String(token.raw ?? '')).body.match(SETEXT_UNDERLINE) : null;
      content.push(setext ? { ...node, attrs: { ...node.attrs, setext: setext[1] } } : node);
    }
  }
  if (box !== null) addInline([]);
  flush();
  if (content[0]?.type !== 'paragraph') content.unshift({ type: 'paragraph', content: [] });
  return content;
}

const PinguListItem = ListItem.extend({
  addAttributes() {
    return {
      ...this.parent?.(),
      marker: { default: null, rendered: false, keepOnSplit: false },
      lazy: { default: false, rendered: false, keepOnSplit: false },
      indent: { default: null, rendered: false, keepOnSplit: false },
    };
  },
  parseMarkdown: (token, helpers) => {
    if (token.type !== 'list_item') return [];
    return { type: 'listItem', content: parseItemContent(token.tokens || [], helpers) };
  },
  renderMarkdown: (node, h, context) => renderContext.item?.(node, h, context) ?? ListItem.config.renderMarkdown(node, h, context),
});

function balancedParens(href) {
  let depth = 0;
  for (let i = 0; i < href.length; i += 1) {
    if (href[i] === '\\') i += 1;
    else if (href[i] === '(') depth += 1;
    else if (href[i] === ')' && --depth < 0) return false;
  }
  return depth === 0;
}

function linkDestination(href) {
  if (href && !/[\s<>]/.test(href) && !/[\u0000-\u001f]/.test(href) && balancedParens(href)) return href;
  return `<${href.replace(/[<>\\]/g, '\\$&')}>`;
}

function referenceDefinitions(links) {
  return Object.entries(links || {}).map(([label, { href, title }]) => {
    const name = label.replace(/[[\]\\]/g, '\\$&');
    const dest = `<${String(href ?? '').replace(/[<>\\]/g, '\\$&')}>`;
    return title ? `[${name}]: ${dest} "${String(title).replace(/["\\]/g, '\\$&')}"` : `[${name}]: ${dest}`;
  }).join('\n');
}

function linkKey(text, href, title) {
  return `${text}\u0000${href}\u0000${title || ''}`;
}

const PinguHeading = Heading.extend({
  addAttributes() {
    return {
      ...this.parent?.(),
      setext: { default: null, rendered: false, keepOnSplit: false },
    };
  },
  renderMarkdown: (node, h, context) => {
    const underline = node.attrs?.setext;
    const level = Number(node.attrs?.level) || 1;
    if (underline && node.content && level === (underline.trim()[0] === '=' ? 1 : 2)) return `${h.renderChildren(node.content)}\n${underline}`;
    return Heading.config.renderMarkdown(node, h, context);
  },
});

const PinguBlockquote = Blockquote.extend({
  renderMarkdown: (node, h, context) => renderContext.quote?.(node, h) ?? Blockquote.config.renderMarkdown(node, h, context),
});

const MarkdownBlock = Node.create({
  name: 'markdownBlock',
  group: 'block',
  atom: true,
  selectable: true,
  addAttributes() {
    return { source: { default: '', rendered: false } };
  },
  parseHTML() {
    return [{ tag: 'pre[data-markdown-block]', getAttrs: (el) => ({ source: el.textContent ?? '' }) }];
  },
  renderHTML({ node }) {
    return ['pre', { 'data-markdown-block': '', class: 'markdown-source', contenteditable: 'false' }, node.attrs.source];
  },
  renderMarkdown: (node) => node.attrs?.source ?? '',
});

const MarkdownInline = Node.create({
  name: 'markdownInline',
  group: 'inline',
  inline: true,
  atom: true,
  selectable: true,
  markdownTokenName: 'image',
  addAttributes() {
    return { source: { default: '', rendered: false } };
  },
  parseHTML() {
    return [{ tag: 'span[data-markdown-inline]', getAttrs: (el) => ({ source: el.textContent ?? '' }) }];
  },
  renderHTML({ node }) {
    return ['span', { 'data-markdown-inline': '', class: 'markdown-source', contenteditable: 'false' }, node.attrs.source];
  },
  parseMarkdown: (token) => ({ type: 'markdownInline', attrs: { source: token.raw ?? '' } }),
  renderMarkdown: (node) => node.attrs?.source ?? '',
});

const PinguCode = Code.extend({ excludes: 'code' });

const PinguLink = Link.extend({
  addProseMirrorPlugins() {
    return (this.parent?.() ?? []).map((plugin) => {
      const append = plugin.spec.appendTransaction;
      if (!append) return plugin;
      plugin.spec.appendTransaction = (transactions, ...rest) => (transactions.some((tr) => tr.getMeta('preventUpdate')) ? undefined : append(transactions, ...rest));
      return plugin;
    });
  },
  renderMarkdown: (node, h, context) => {
    const href = node.attrs?.href ?? '';
    const title = node.attrs?.title ?? '';
    const text = h.renderChildren(node);
    const shown = context?.meta?.markText ?? text;
    const ref = renderContext.refs?.get(linkKey(shown, href, title));
    if (ref !== undefined) return `[${text}]${ref}`;
    if (!title && renderContext.angled?.has(shown) && (href === shown || href === `mailto:${shown}`)) return `<${text}>`;
    if (!title && shown === href && /^https?:\/\/[^\s<>]+$/.test(href)) return text;
    if (!title && (href === `mailto:${shown}` || href === `http://${shown}`) && !/[\s<>]/.test(shown)) return text;
    const dest = linkDestination(href);
    return title ? `[${text}](${dest} "${title.replace(/["\\]/g, '\\$&')}")` : `[${text}](${dest})`;
  },
});

export function editorExtensions() {
  return [
    StarterKit.configure({
      underline: false,
      link: false,
      bulletList: false,
      orderedList: false,
      listItem: false,
      codeBlock: false,
      blockquote: false,
      heading: false,
      paragraph: false,
      code: false,
    }),
    PinguCode,
    PinguParagraph,
    PinguHeading,
    PinguBlockquote,
    PinguCodeBlock,
    PinguListItem,
    MarkdownBlock,
    MarkdownInline,
    looseAware(BulletList),
    looseAware(OrderedList),
    PinguLink.configure({ openOnClick: false, autolink: true, linkOnPaste: true, enableClickSelection: false }),
    PinguTaskList,
    TaskItem.configure({ nested: true }),
    PinguTable.configure({ resizable: false }),
    TableRow,
    TableHeader,
    TableCell,
    Markdown.configure({ indentation: { style: 'space', size: 2 } }),
  ];
}

function classify(ch) {
  if (ch === undefined || WHITESPACE.test(ch)) return 'space';
  if (ASCII_PUNCTUATION.test(ch) || /\p{P}|\p{S}/u.test(ch)) return 'punct';
  return 'word';
}

function delimiterCanAct(ch, prev, next) {
  const before = classify(prev);
  const after = classify(next);
  const left = after !== 'space' && (after !== 'punct' || before !== 'word');
  const right = before !== 'space' && (before !== 'punct' || after !== 'word');
  if (ch === '_') {
    return (left && (!right || before === 'punct')) || (right && (!left || after === 'punct'));
  }
  return left || right;
}

function escapeLineStart(line) {
  if (/^ {0,3}([-*_])( *\1){2,} *$/.test(line)) return line.replace(/^( *)(.)/, '$1\\$2');
  if (/^ {0,3}(=+|-+) *$/.test(line)) return line.replace(/^( *)(.)/, '$1\\$2');
  return line
    .replace(/^( {0,3})(#{1,6})(?=\s|$)/, '$1\\$2')
    .replace(/^( {0,3})([-+*])(?=\s|$)/, '$1\\$2')
    .replace(/^( {0,3}\d{1,9})([.)])(?=\s|$)/, '$1\\$2')
    .replace(/^( {0,3})>/, '$1\\>')
    .replace(/^( {0,3})(`{3,}|~{3,})/, (m, sp, fence) => sp + '\\' + fence);
}

function neighbourChar(parent, node, offset) {
  const siblings = Array.isArray(parent?.content) ? parent.content : null;
  const index = siblings ? siblings.indexOf(node) : -1;
  if (index < 0) return '*';
  const sibling = siblings[index + offset];
  if (!sibling) return undefined;
  if (sibling.type !== 'text') return '\n';
  return '*';
}

function escapeInline(text, tier, prevEdge, nextEdge) {
  let out = '';
  for (let i = 0; i < text.length; i += 1) {
    const ch = text[i];
    const prev = i > 0 ? text[i - 1] : prevEdge;
    const next = i + 1 < text.length ? text[i + 1] : nextEdge;
    let escape = false;
    if (ch === '\\') {
      escape = next === undefined || next === '\n' || ASCII_PUNCTUATION.test(next);
    } else if (tier === TIER_FULL) {
      escape = /[`*_[\]~]/.test(ch);
    } else if (tier === TIER_FLANKING) {
      if (ch === '`') escape = true;
      else if (ch === '*' || ch === '_') escape = delimiterCanAct(ch, prev, next);
      else if (ch === '~') escape = (prev === '~' || next === '~') && delimiterCanAct(ch, prev, next);
      else if (ch === ']') escape = next === '(' || next === '[' || next === ':';
      else if (ch === '[') escape = next === '^';
    }
    if (escape) out += '\\';
    if (ch === '<' && (tier === TIER_FULL || (tier === TIER_FLANKING && /[A-Za-z/!?]/.test(next ?? '')))) out += '&lt;';
    else if (ch === '>' && tier === TIER_FULL) out += '&gt;';
    else if (ch === '&' && (tier === TIER_FULL || (tier === TIER_FLANKING && /^&#?\w+;/.test(text.slice(i))))) out += '&amp;';
    else out += ch;
  }
  return out;
}

const CODE_SPAN = Symbol('codeSpan');

function codeSpan(text) {
  const runs = new Set((text.match(/`+/g) || []).map((run) => run.length));
  let length = 1;
  while (runs.has(length)) length += 1;
  const fence = '`'.repeat(length);
  const flat = text.replace(/\n/g, ' ');
  const pad = /^`|`$/.test(text) || (/[^ ]/.test(flat) && /^ /.test(flat) && / $/.test(flat)) ? ' ' : '';
  return `${fence}${pad}${text}${pad}${fence}`;
}

function codeAsSpan(node) {
  if (node?.type !== 'text' || !node.text || !(node.marks || []).some((mark) => mark.type === 'code')) return node;
  const marks = node.marks.filter((mark) => mark.type !== 'code');
  const trail = node.text.match(/\n[ \t\n]*$/)?.[0] ?? '';
  const rest = node.text.slice(0, node.text.length - trail.length);
  const lead = rest.match(/^[ \t\n]*\n/)?.[0] ?? '';
  const body = rest.slice(lead.length);
  if (!body) return { ...node, marks };
  return [
    ...(lead ? [{ ...node, text: lead, marks }] : []),
    { ...node, text: codeSpan(body), marks, [CODE_SPAN]: true },
    ...(trail ? [{ ...node, text: trail, marks }] : []),
  ];
}

function makeEncoder(state) {
  return (text, node, parent) => {
    if (node?.[CODE_SPAN]) return text;
    const inCode = CODE_TYPES.has(parent?.type)
      || (node.marks || []).some((mark) => CODE_TYPES.has(typeof mark === 'string' ? mark : mark.type));
    if (inCode) return text;
    const prevEdge = neighbourChar(parent, node, -1);
    const nextEdge = neighbourChar(parent, node, 1);
    const escaped = escapeInline(text, state.tier, prevEdge, nextEdge);
    const atBlockStart = prevEdge === undefined && (state.tier > TIER_NONE || !(node.marks || []).length);
    return escaped
      .split('\n')
      .map((line, i) => ((i > 0 ? state.tier > TIER_NONE : atBlockStart) ? escapeLineStart(line) : line))
      .join('\n');
  };
}

function isEmptyParagraph(node) {
  return node?.type === 'paragraph' && (!Array.isArray(node.content) || node.content.length === 0);
}

function stripEmptyParagraphs(node) {
  if (!Array.isArray(node?.content)) return node;
  const children = node.content.map(stripEmptyParagraphs);
  const canDrop = node.type === 'doc' || node.type === 'blockquote';
  const kept = canDrop ? children.filter((child) => !isEmptyParagraph(child)) : children;
  return { ...node, content: kept.length ? kept : children.slice(0, 1) };
}

const EDGE_TRIMMED = new Set(['paragraph', 'heading', 'tableHeader', 'tableCell']);

function trimTextblockEdges(node) {
  if (!Array.isArray(node?.content)) return node;
  if (!EDGE_TRIMMED.has(node.type)) return { ...node, content: node.content.map(trimTextblockEdges) };
  const content = node.content.map((child) => ({ ...child }));
  const trim = (index, pattern) => {
    const child = content[index];
    if (child?.type === 'text' && typeof child.text === 'string') child.text = child.text.replace(pattern, '');
  };
  trim(0, /^[ \t]+/);
  trim(content.length - 1, /[ \t]+$/);
  content.forEach((child, i) => {
    if (child.type !== 'hardBreak') return;
    trim(i - 1, /[ \t]+$/);
    trim(i + 1, /^[ \t]+/);
  });
  const kept = content.filter((child) => child.type !== 'text' || child.text);
  return kept.length ? { ...node, content: kept } : { ...node, content: undefined };
}

const FRONT_MATTER = /^---[ \t]*\n(?:[\s\S]*?\n)?(?:---|\.\.\.)[ \t]*(?:\n|$)/;
const LIST_TYPES = new Set(['bulletList', 'orderedList', 'taskList']);
const ENDS_AT_LINE = new Set(['heading', 'horizontalRule', 'codeBlock']);
const BLANK_LINE = /\n[ \t]*\n/;
const TASK_BOX = /^([ \t]*[-*+][ \t]+\[)[ xX](\])/;
const TASK_BOX_INNER = /^\[[ xX]\](?:[ \t]+|$)/;
let tildeGuardInstalled = false;

function installTildeGuard(instance) {
  if (tildeGuardInstalled || typeof instance?.use !== 'function') return;
  tildeGuardInstalled = true;
  instance.use({ tokenizer: { del: (src) => (/^~~(?!~)/.test(src) ? false : undefined) } });
}

function splitTrailing(raw) {
  const match = raw.match(/\n[ \t\n]*$/);
  if (!match) return { body: raw, sep: '' };
  return { body: raw.slice(0, match.index), sep: match[0] };
}

function splitLeading(raw) {
  const match = raw.match(/^(?:[ \t]*\n)+/);
  if (!match) return { lead: '', rest: raw };
  return { lead: match[0], rest: raw.slice(match[0].length) };
}

function widthOf(prefix, start = 0) {
  let col = start;
  for (const ch of prefix) col += ch === '\t' ? 4 - (col % 4) : 1;
  return col - start;
}

function indentOf(line) {
  return widthOf(line.match(/^[ \t]*/)[0]);
}

function stripIndent(line, cols) {
  let col = 0;
  let i = 0;
  while (i < line.length && col < cols && (line[i] === ' ' || line[i] === '\t')) {
    const next = line[i] === '\t' ? col + 4 - (col % 4) : col + 1;
    if (next > cols) return ' '.repeat(next - cols) + line.slice(i + 1);
    col = next;
    i += 1;
  }
  return line.slice(i);
}

function padText(lines, cols) {
  for (const line of lines) {
    if (!line.trim() || indentOf(line) < cols) continue;
    const prefix = line.slice(0, line.length - stripIndent(line, cols).length);
    if (/^[ \t]*$/.test(prefix) && widthOf(prefix) === cols) return prefix;
  }
  return ' '.repeat(cols);
}

function listChunks(text) {
  const lines = text.split('\n');
  const first = lines.findIndex((line) => LIST_MARKER.test(line));
  if (first < 0) return [];
  const base = indentOf(lines[first]);
  const kind = (line) => line.match(LIST_MARKER)?.[1].replace(/^\d+/, '0');
  const want = kind(lines[first]);
  const starts = [];
  let fence = null;
  lines.forEach((line, i) => {
    if (i < first) return;
    const fenceMatch = line.match(/^[ \t]*(`{3,}|~{3,})/);
    if (fence) {
      if (fenceMatch && fenceMatch[1][0] === fence[0] && fenceMatch[1].length >= fence.length) fence = null;
      return;
    }
    const afterMarker = fenceMatch ? null : line.replace(MARKER_WITH_SPACE, '').match(/^(`{3,})(?!.*`)|^(~{3,})/);
    const opener = fenceMatch?.[1] ?? afterMarker?.[1] ?? afterMarker?.[2];
    if (opener) fence = opener;
    if (indentOf(line) === base && kind(line) === want) starts.push(i);
  });
  return starts.map((start, k) => {
    const end = k + 1 < starts.length ? starts[k + 1] : lines.length;
    const chunk = lines.slice(start, end).join('\n') + (end < lines.length ? '\n' : '');
    return splitTrailing(chunk);
  });
}

function normalise(node) {
  return trimTextblockEdges(stripEmptyParagraphs(node));
}

function startsWithBlock(item) {
  const [first, second] = item?.content || [];
  return isEmptyParagraph(first) && Boolean(second) && second.type !== 'paragraph';
}

function startsWithEmptyLine(item) {
  const [first, second] = item?.content || [];
  return isEmptyParagraph(first) && (!second || second.type === 'paragraph');
}

function withoutEmptyFirstLine(node) {
  if (!Array.isArray(node?.content)) return node;
  const content = node.content.map(withoutEmptyFirstLine);
  const drop = node.type === 'listItem' && content.length > 1 && startsWithEmptyLine({ content });
  return { ...node, content: drop ? content.slice(1) : content };
}

function itemChildren(item) {
  const children = item.content || [];
  return startsWithBlock(item) ? children.slice(1) : children;
}

function angledAutolinks(source) {
  const found = new Set([...source.matchAll(/<([a-z][a-z0-9+.-]{1,31}:[^\s<>]*|[^\s<>@]+@[^\s<>@]+)>/gi)].map((match) => match[1]));
  return new Set([...found].filter((link) => 2 * (source.split(`<${link}>`).length - 1) >= source.split(link).length - 1));
}

function collectReferenceLinks(token, refs) {
  if (!token || typeof token !== 'object') return;
  if (Array.isArray(token)) {
    token.forEach((child) => collectReferenceLinks(child, refs));
    return;
  }
  if (token.type === 'link' && typeof token.raw === 'string' && typeof token.text === 'string' && !token.raw.endsWith(')') && token.raw.startsWith(`[${token.text}]`)) {
    refs.set(linkKey(token.text, token.href, token.title), token.raw.slice(token.text.length + 2));
  }
  for (const key of ['tokens', 'items', 'header', 'rows']) collectReferenceLinks(token[key], refs);
}

function createStore(lexer, source = '') {
  return {
    refs: new Map(),
    lexer,
    angled: angledAutolinks(source),
    ids: new Map(),
    order: [],
    blocks: new Map(),
    children: new Map(),
    items: new Map(),
    pairs: new Map(),
    rows: new Map(),
    extraAfter: new Map(),
    extraBefore: new Map(),
    delimiters: new Map(),
    after: new Map(),
    before: new Map(),
    topPairs: new Map(),
    topAfter: new Map(),
    topBefore: new Map(),
    lead: '',
    tail: '\n',
    defs: '',
    eol: '\n',
    blank: '',
  };
}

function idOf(store, fp, create) {
  let id = store.ids.get(fp);
  if (id === undefined && create) {
    id = store.ids.size;
    store.ids.set(fp, id);
  }
  return id;
}

function remember(map, key, value) {
  const list = map.get(key);
  if (list) list.push(value);
  else map.set(key, [value]);
}

function recordSeparator(store, prev, next, sep) {
  store.pairs.set(`${prev.id},${next.id}`, sep);
  if (!store.after.has(prev.id)) store.after.set(prev.id, { sep, type: next.type });
  if (!store.before.has(next.id)) store.before.set(next.id, { sep, type: prev.type });
}

function cellStarts(line) {
  const lead = line.match(/^[ \t]*\|?/)[0].length;
  const starts = [lead];
  for (let i = lead; i < line.length; i += 1) {
    if (line[i] === '\\') i += 1;
    else if (line[i] === '|') starts.push(i + 1);
  }
  if (starts.length > 1 && !line.slice(starts[starts.length - 1]).trim()) starts.pop();
  return starts;
}

function recordTable(store, body, table) {
  const lines = body.split('\n');
  const rows = table.content || [];
  if (lines.length !== rows.length + 1 || !rows.length) return;
  const columns = rows.reduce((max, row) => Math.max(max, (row.content || []).length), 0);
  const ids = rows.map((row) => idOf(store, JSON.stringify(row), true));
  rows.forEach((row, i) => {
    const source = lines[i === 0 ? 0 : i + 1];
    remember(store.rows, ids[i], source);
    const starts = cellStarts(source);
    if (starts.length <= columns) return;
    const extra = source.slice(starts[columns]);
    if (i > 0) store.extraAfter.set(ids[i - 1], extra);
    if (i + 1 < rows.length) store.extraBefore.set(ids[i + 1], extra);
  });
  const aligns = Array.from({ length: columns }, (_, i) => rows.find((row) => row.content?.[i]?.attrs?.align)?.content[i].attrs.align ?? null);
  store.delimiters.set(tableShape(columns, aligns), lines[1]);
}

function annotateList(text, items) {
  const chunks = listChunks(text);
  if (!chunks.length || chunks.length !== items.length) return;
  chunks.forEach((chunk, i) => {
    const item = items[i];
    if (item.type === 'listItem') {
      const match = chunk.body.match(MARKER_WITH_SPACE);
      const marker = match ? match[1] + match[2] + (match[3] || ' ') : null;
      const base = match ? widthOf(match[1]) : 0;
      const lazy = chunk.body.split(/\n[ \t]*\n/)[0].split('\n').slice(1).some((line) => line.trim() && indentOf(line) <= base);
      const cols = match ? continuationIndent(chunk.body, widthOf(match[0])) : null;
      const indent = cols !== null ? padText(chunk.body.split('\n').slice(1), cols) : null;
      item.attrs = { ...item.attrs, ...(marker ? { marker } : {}), ...(lazy ? { lazy } : {}), ...(indent !== null ? { indent } : {}) };
    }
    const nestedLists = (item.content || []).filter((child) => LIST_TYPES.has(child.type));
    if (nestedLists.length !== 1) return;
    const lines = (itemInner(chunk.body) ?? chunk.body).split('\n');
    const rest = LIST_TYPES.has(itemChildren(item)[0]?.type) ? lines : lines.slice(1);
    const at = rest.findIndex((line) => LIST_MARKER.test(line));
    if (at >= 0) annotateList(rest.slice(at).join('\n'), nestedLists[0].content || []);
  });
}

function recordList(store, text, items) {
  const chunks = listChunks(text);
  if (!chunks.length || chunks.length !== items.length) return;
  let prev = null;
  chunks.forEach((chunk, i) => {
    const item = items[i];
    const id = idOf(store, JSON.stringify(item), true);
    remember(store.items, id, chunk.body);
    if (prev) recordSeparator(store, prev, { id, type: item.type }, chunks[i - 1].sep);
    prev = { id, type: item.type };
    const inner = itemInner(chunk.body);
    if (inner !== null) recordContainer(store, item.type === 'taskItem' ? inner.replace(TASK_BOX_INNER, '') : inner, itemChildren(item));
  });
}

function continuationIndent(body, offset) {
  const base = indentOf(body);
  const indents = body.split('\n').slice(1).filter((line) => line.trim()).map(indentOf).filter((n) => n > base);
  return indents.length ? Math.min(offset, ...indents) : null;
}

function itemInner(body) {
  const match = body.match(MARKER_WITH_SPACE);
  if (!match) return null;
  const offset = match[0].length;
  const width = widthOf(match[0]);
  const pad = continuationIndent(body, width) ?? width;
  const lines = body.split('\n');
  return [lines[0].slice(offset), ...lines.slice(1).map((line) => stripIndent(line, pad))].join('\n');
}

function quoteInner(body) {
  return body.split('\n').map((line) => line.replace(/^ {0,3}> ?/, '')).join('\n');
}

function sliceBlocks(lexer, text) {
  const slices = [];
  let lead = '';
  const tokens = lexer.lex(text);
  for (const token of tokens) {
    const raw = String(token.raw ?? '');
    const { lead: leading, rest } = splitLeading(raw);
    const target = slices.length ? slices[slices.length - 1] : null;
    if (token.type === 'space' || !rest.trim()) {
      if (target) target.sep += raw;
      else lead += raw;
      continue;
    }
    if (target) target.sep += leading;
    else lead += leading;
    slices.push({ token, ...splitTrailing(rest) });
  }
  for (const slice of slices) {
    const spaces = slice.sep.match(/^[ \t]+(?=\n|$)/);
    if (!spaces) continue;
    slice.body += spaces[0];
    slice.sep = slice.sep.slice(spaces[0].length);
  }
  return { lead, slices, links: tokens.links };
}

function recordContainer(store, inner, children) {
  const { slices } = sliceBlocks(store.lexer(), inner);
  if (slices.length !== children.length) return;
  slices.forEach((slice, i) => {
    const child = children[i];
    const id = idOf(store, JSON.stringify(child), true);
    remember(store.children, id, { ids: [id], body: slice.body });
    if (i > 0) recordSeparator(store, { id: idOf(store, JSON.stringify(children[i - 1])), type: children[i - 1].type }, { id, type: child.type }, slices[i - 1].sep);
    recordNested(store, slice.body, child);
  });
}

function recordNested(store, body, node) {
  if (LIST_TYPES.has(node.type)) recordList(store, body, node.content || []);
  else if (node.type === 'blockquote') recordContainer(store, quoteInner(body), node.content || []);
  else if (node.type === 'table') recordTable(store, body, node);
}

function pickSeparator(store, prev, next, fallback, isBlockLevel, own = {}) {
  if (own.pair !== undefined) return own.pair;
  if (prev.id !== undefined && next.id !== undefined) {
    const sep = store.pairs.get(`${prev.id},${next.id}`);
    if (sep !== undefined) return sep;
  }
  const after = own.after ?? (prev.id === undefined ? undefined : store.after.get(prev.id));
  const before = own.before ?? (next.id === undefined ? undefined : store.before.get(next.id));
  const usable = (entry, neighbourType) => entry && entry.sep.includes('\n')
    && (!isBlockLevel || BLANK_LINE.test(entry.sep) || entry.type === neighbourType || ENDS_AT_LINE.has(prev.type));
  if (usable(after, next.type)) return after.sep;
  if (usable(before, prev.type)) return before.sep;
  return fallback;
}

const SOURCE_ATTRS = ['marker', 'lazy', 'indent', 'setext'];

function withoutSourceAttrs(node) {
  if (!node || typeof node !== 'object') return node;
  const copy = { ...node };
  if (copy.attrs && SOURCE_ATTRS.some((key) => key in copy.attrs)) {
    copy.attrs = { ...copy.attrs };
    for (const key of SOURCE_ATTRS) delete copy.attrs[key];
  }
  if (Array.isArray(copy.content)) copy.content = copy.content.map(withoutSourceAttrs);
  return copy;
}

export function sameContent(a, b) {
  const json = (doc) => JSON.stringify(withoutSourceAttrs(stripEmptyParagraphs(doc.toJSON())));
  return json(a) === json(b);
}

function sameDoc(schema, a, b) {
  try {
    return schema.nodeFromJSON(withoutSourceAttrs(a)).eq(schema.nodeFromJSON(withoutSourceAttrs(b)));
  } catch {
    return false;
  }
}

/**
 * Adds Markdown helpers to a Tiptap editor built with editorExtensions().
 * Returns { parse(markdown), serialize() }. parse() remembers the source of every block,
 * and serialize() writes unedited blocks back byte for byte, so only edited blocks are
 * re-rendered, as canonical Markdown with the fewest escapes that reparse to the same document.
 */
export function attachMarkdown(editor) {
  const manager = editor.markdown;
  installTildeGuard(manager.instance);
  manager.parseHTMLToken = (token) => {
    const source = String(token.raw ?? token.text ?? '');
    if (!source.trim()) return null;
    if (token.block) return { type: 'markdownBlock', attrs: { source: splitTrailing(source).body } };
    return { type: 'markdownInline', attrs: { source } };
  };
  const state = { tier: TIER_NONE };
  manager.encodeTextForMarkdown = makeEncoder(state);
  const renderMarked = manager.renderNodesWithMarkBoundaries.bind(manager);
  manager.renderNodesWithMarkBoundaries = (nodes, ...rest) => renderMarked(nodes.flatMap(codeAsSpan), ...rest);
  const fingerprints = new WeakMap();
  let store = createStore(() => manager.createLexer());
  let used = new Map();

  const fingerprint = (node) => {
    let fp = fingerprints.get(node);
    if (fp === undefined) {
      fp = JSON.stringify(normalise(node.toJSON()));
      fingerprints.set(node, fp);
    }
    return fp;
  };

  const take = (map, id) => {
    const list = id === undefined ? undefined : map.get(id);
    if (!list) return undefined;
    const key = `${map === store.items ? 'i' : map === store.rows ? 'r' : map === store.children ? 'c' : 'b'}${id}`;
    const n = used.get(key) ?? 0;
    used.set(key, n + 1);
    return list[Math.min(n, list.length - 1)];
  };

  const renderList = (node, h, joiner) => {
    const SPLIT = '\u0000\u0001\u0000';
    const parts = h.renderChildren(node.content, SPLIT).split(SPLIT);
    if (parts.length !== node.content.length) return parts.join(joiner);
    const entries = node.content.map((item, i) => {
      const id = idOf(store, JSON.stringify(item));
      let text = take(store.items, id);
      if (text === undefined && item.type === 'taskItem') {
        const checked = Boolean(item.attrs?.checked);
        const flipped = idOf(store, JSON.stringify({ ...item, attrs: { ...item.attrs, checked: !checked } }));
        const original = take(store.items, flipped);
        if (original !== undefined && TASK_BOX.test(original)) text = original.replace(TASK_BOX, `$1${checked ? 'x' : ' '}$2`);
      }
      return { id, type: item.type, item, text, known: text !== undefined, rendered: parts[i] };
    });
    entries.forEach((entry, i) => {
      if (entry.text !== undefined) return;
      const marker = entry.item.attrs?.marker ?? inferMarker(entries[i - 1]?.text, entries[i + 1]?.text, node.type);
      const old = entry.rendered.match(MARKER_WITH_SPACE);
      entry.text = marker && entry.item.type === 'listItem' && old
        ? shiftContinuation(entry.rendered.replace(MARKER_WITH_SPACE, marker), widthOf(marker) - widthOf(old[0]))
        : entry.rendered;
      if (entry.item.type === 'listItem' && !entry.item.attrs?.lazy) entry.text = indentContinuation(entry.text);
      if (entry.item.type === 'listItem') entry.text = entry.text.replace(BARE_MARKER_LINE, '$1');
    });
    const counts = new Map();
    entries.forEach((entry, i) => {
      if (i === 0 || !entry.known || !entries[i - 1].known) return;
      const sep = pickSeparator(store, entries[i - 1], entry, null, false);
      if (sep) counts.set(sep, (counts.get(sep) || 0) + 1);
    });
    const usual = [...counts].sort((a, b) => b[1] - a[1])[0]?.[0];
    const between = (i) => {
      const previous = entries[i - 1];
      const entry = entries[i];
      const following = entries.slice(i + 1).find((other) => other.known);
      const inserted = following ? store.pairs.has(`${previous.id},${following.id}`) : !store.after.has(previous.id);
      if (usual && !entry.known && previous.known && inserted) return usual;
      return pickSeparator(store, previous, entry, joiner, false);
    };
    return entries.map((entry, i) => (i === 0 ? '' : between(i)) + entry.text).join('');
  };

  const childParts = (node, h) => {
    let known = false;
    const parts = node.content.map((child, i) => {
      const id = idOf(store, JSON.stringify(child));
      const group = take(store.children.has(id) ? store.children : store.blocks, id);
      if (group && group.ids.length === 1) {
        known = true;
        return { id, type: child.type, text: group.body };
      }
      const text = h.renderChild(child, i);
      return { id, type: child.type, text: child.type === 'paragraph' ? text.replace(/\n[ \t]+/g, '\n') : text };
    });
    return { parts, known };
  };

  const joinParts = (parts, fallback) => parts.map((part, i) => (i === 0 ? '' : pickSeparator(store, parts[i - 1], part, fallback(part), false)) + part.text).join('');

  const renderItem = (node, h, context) => {
    const marker = node.attrs?.marker ?? (node.content?.length > 1 ? provisionalMarker(context) : null);
    if (!marker || !node.content?.length) return undefined;
    const { parts } = childParts(node, h);
    let bare = startsWithEmptyLine(node);
    if (startsWithBlock(node) || bare) parts.shift();
    while (parts.length && parts[0].text === '') {
      parts.shift();
      bare = true;
    }
    if (!parts.length) return marker.trimEnd();
    const pad = typeof node.attrs?.indent === 'string' ? node.attrs.indent : ' '.repeat(widthOf(marker));
    const base = marker.match(/^[ \t]*/)[0];
    const lazy = Boolean(node.attrs?.lazy) && !bare;
    parts.forEach((part, i) => {
      part.text = part.text.split('\n').map((line, k) => {
        if (!line || (i === 0 && k === 0 && !bare)) return line;
        return (i === 0 && lazy ? base : pad) + line;
      }).join('\n');
    });
    const body = joinParts(parts, (part) => (part.type === 'paragraph' ? '\n\n' : '\n'));
    return bare ? `${marker.trimEnd()}\n${body}` : marker + body;
  };

  const renderQuote = (node, h) => {
    if (!node.content?.length) return undefined;
    const { parts, known } = childParts(node, h);
    if (!known) return undefined;
    return joinParts(parts, () => '\n\n').split('\n').map((line) => (line.trim() ? `> ${line}` : '>')).join('\n');
  };

  const originalRow = (row) => take(store.rows, idOf(store, JSON.stringify(row)));
  const originalDelimiter = (shape) => store.delimiters.get(shape);
  const extraCells = (rows, i) => {
    const id = (row) => (row ? idOf(store, JSON.stringify(normalise(row))) : undefined);
    const before = id(rows[i - 1]);
    if (before !== undefined && store.extraAfter.has(before)) return store.extraAfter.get(before);
    const after = id(rows[i + 1]);
    if (after !== undefined && store.extraBefore.has(after)) return store.extraBefore.get(after);
    return undefined;
  };

  const renderTier = (json, tier) => {
    state.tier = tier;
    Object.assign(renderContext, { render: renderList, row: originalRow, extraCells, delimiter: originalDelimiter, item: renderItem, quote: renderQuote, angled: store.angled, refs: store.refs });
    try {
      return manager.serialize(json).replace(/\n+$/, '');
    } finally {
      Object.assign(renderContext, { render: null, row: null, extraCells: null, delimiter: null, item: null, quote: null, angled: null, refs: null });
    }
  };

  const reparsesTo = (body, doc) => sameDoc(editor.schema, withoutEmptyFirstLine(stripEmptyParagraphs(manager.parse(store.defs ? `${body}\n\n${store.defs}\n` : body))), withoutEmptyFirstLine(doc));

  const renderBlock = (json) => {
    if (isEmptyParagraph(json)) return '';
    const doc = { type: 'doc', content: [json] };
    const usedBefore = new Map(used);
    let fallback = null;
    for (const tier of [TIER_NONE, TIER_FLANKING, TIER_FULL]) {
      used = new Map(usedBefore);
      const body = renderTier(doc, tier);
      if (reparsesTo(body, doc)) return body;
      if (tier === TIER_FLANKING) fallback = { body, used };
    }
    used = fallback.used;
    return fallback.body;
  };

  const restoreLines = (original, rendered, json) => {
    if (original === undefined || original === rendered) return rendered;
    const doc = { type: 'doc', content: [json] };
    for (const [key, loose] of [[looseLineKey, true], [looseLineKey, false], [indentLineKey, false]]) {
      const candidate = mergeLines(original, rendered, key, loose);
      if (candidate !== rendered && reparsesTo(candidate, doc)) return candidate;
    }
    return rendered;
  };

  const restoreUntouchedLines = (entries) => {
    let start = 0;
    for (let i = 0; i <= entries.length; i += 1) {
      if (i < entries.length && entries[i].json) continue;
      const run = entries.slice(start, i);
      const before = start > 0 ? entries[start - 1].index : -1;
      const after = i < entries.length ? entries[i].index : store.order.length;
      if (run.length && Number.isInteger(before) && Number.isInteger(after) && after - before - 1 === run.length) {
        run.forEach((entry, k) => {
          entry.text = restoreLines(store.order[before + 1 + k], entry.text, entry.json);
        });
      }
      start = i + 1;
    }
  };

  return {
    parse(markdown, { keep = true } = {}) {
      const raw = String(markdown ?? '');
      const text = raw.replace(/\r\n?/g, '\n');
      const next = createStore(() => manager.createLexer(), text);
      if (raw !== text) next.eol = ['\r\n', '\r'].find((eol) => text.replace(/\n/g, eol) === raw) ?? '\n';
      const content = [];
      const groups = [];
      let rest = text;
      const front = text.match(FRONT_MATTER);
      if (front) {
        const { body, sep } = splitTrailing(front[0]);
        groups.push({ nodes: [{ type: 'markdownBlock', attrs: { source: body } }], body, sep, token: null });
        rest = text.slice(front[0].length);
      }
      const lexer = manager.createLexer();
      const previousLexer = manager.activeParseLexer;
      manager.activeParseLexer = lexer;
      try {
        const { lead, slices, links } = sliceBlocks(lexer, rest);
        next.defs = referenceDefinitions(links);
        if (groups.length) groups[0].sep += lead;
        else next.lead = lead;
        for (const { token, body, sep } of slices) {
          let nodes = manager.parseTokens([token], false).filter((node) => node && node.type);
          if (!nodes.length) nodes = [{ type: 'markdownBlock', attrs: { source: body } }];
          collectReferenceLinks(token, next.refs);
          const setext = token.type === 'heading' && nodes.length === 1 && nodes[0].type === 'heading' ? body.match(SETEXT_UNDERLINE) : null;
          if (setext) nodes[0].attrs = { ...nodes[0].attrs, setext: setext[1] };
          groups.push({ nodes, body, sep, token });
        }
      } finally {
        manager.activeParseLexer = previousLexer;
      }
      if (!groups.length) {
        next.lead = '';
        next.blank = text;
      }
      next.tail = groups.length ? groups[groups.length - 1].sep : '';
      let prev = null;
      for (const group of groups.flatMap((g) => splitListGroup(g, editor.schema))) {
        if (group.token && group.nodes.every((node) => LIST_TYPES.has(node.type))) {
          annotateList(group.body, group.nodes.flatMap((node) => node.content || []));
        }
        const normalised = group.nodes.map((node) => normalise(editor.schema.nodeFromJSON(node).toJSON()));
        const ids = normalised.map((node) => idOf(next, JSON.stringify(node), true));
        remember(next.blocks, ids[0], { ids, body: group.body, index: next.order.length });
        next.order.push(group.body);
        if (prev) {
          recordSeparator(next, prev, { id: ids[0], type: normalised[0].type }, prev.sep);
          remember(next.topPairs, `${prev.id},${ids[0]}`, prev.sep);
          remember(next.topAfter, prev.id, { sep: prev.sep, type: normalised[0].type });
          remember(next.topBefore, ids[0], { sep: prev.sep, type: prev.type });
        }
        prev = { id: ids[ids.length - 1], type: normalised[normalised.length - 1].type, sep: group.sep };
        const lists = normalised.filter((node) => LIST_TYPES.has(node.type));
        if (lists.length > 1 && lists.length === normalised.length && group.token) {
          recordList(next, group.body, lists.flatMap((list) => list.content || []));
        } else if (normalised.length === 1 && group.token) recordNested(next, group.body, normalised[0]);
        content.push(...group.nodes);
      }
      if (keep) store = next;
      return { type: 'doc', content };
    },
    serialize() {
      used = new Map();
      const children = [];
      editor.state.doc.forEach((child) => children.push(child));
      const entries = [];
      for (let i = 0; i < children.length; i += 1) {
        const child = children[i];
        const id = idOf(store, fingerprint(child));
        const pool = store.blocks.has(id) ? store.blocks : store.children;
        const candidates = id === undefined ? null : pool.get(id);
        const match = candidates?.find((candidate) => candidate.ids.every((want, k) => {
          const other = children[i + k];
          return other && idOf(store, fingerprint(other)) === want;
        }));
        if (match) {
          const chosen = take(pool, id);
          const group = chosen && chosen.ids.length === match.ids.length && chosen.ids.every((want, k) => want === match.ids[k]) ? chosen : match;
          entries.push({ id: group.ids[group.ids.length - 1], firstId: id, type: children[i + group.ids.length - 1].type.name, text: group.body, index: group.index });
          i += group.ids.length - 1;
          continue;
        }
        const json = normalise(child.toJSON());
        const text = renderBlock(json);
        if (!text) continue;
        entries.push({ id, firstId: id, type: child.type.name, text, json });
      }
      restoreUntouchedLines(entries);
      let out = store.blank;
      if (entries.length) {
        out = store.lead;
        const seen = new Map();
        const occurrence = (key) => {
          const n = seen.get(key) ?? 0;
          seen.set(key, n + 1);
          return n;
        };
        entries.forEach((entry, i) => {
          entry.firstOcc = occurrence(`f${entry.firstId}`);
          entry.lastOcc = entry.firstId === entry.id ? entry.firstOcc : occurrence(`l${entry.id}`);
          if (i > 0) {
            const previous = entries[i - 1];
            const pairKey = `${previous.id},${entry.firstId}`;
            const own = {
              pair: store.topPairs.get(pairKey)?.[occurrence(`p${pairKey}`)],
              after: previous.id === undefined ? undefined : store.topAfter.get(previous.id)?.[previous.lastOcc],
              before: entry.firstId === undefined ? undefined : store.topBefore.get(entry.firstId)?.[entry.firstOcc],
            };
            out += pickSeparator(store, previous, { ...entry, id: entry.firstId }, '\n\n', true, own);
          }
          out += entry.text;
        });
        out += store.tail;
      }
      return store.eol === '\n' ? out : out.replace(/\n/g, store.eol);
    },
  };
}

function shiftContinuation(text, cols) {
  if (cols <= 0) return text;
  return text.split('\n').map((line, i) => (i > 0 && line.trim() ? ' '.repeat(cols) + line : line)).join('\n');
}

const AUTOLINK = /<((?:[a-z][a-z0-9+.-]{1,31}:[^\s<>]*)|(?:[^\s<>@]+@[^\s<>@]+))>/gi;

function looseLineKey(line) {
  return line.trim().replace(/\\([!-/:-@[-`{-~])/g, '$1').replace(AUTOLINK, '$1');
}

function indentLineKey(line) {
  return line.trimStart();
}

function leadingSpace(line) {
  return line.match(/^[ \t]*/)[0];
}

function matchedLines(ka, kb) {
  const pairs = [];
  let s = 0;
  while (s < ka.length && s < kb.length && ka[s] === kb[s]) {
    pairs.push([s, s]);
    s += 1;
  }
  let e = 0;
  while (e < ka.length - s && e < kb.length - s && ka[ka.length - 1 - e] === kb[kb.length - 1 - e]) e += 1;
  const n = ka.length - s - e;
  const m = kb.length - s - e;
  if (n > 0 && m > 0 && n * m <= 1000000) {
    const table = Array.from({ length: n + 1 }, () => new Uint32Array(m + 1));
    for (let i = n - 1; i >= 0; i -= 1) {
      for (let j = m - 1; j >= 0; j -= 1) {
        table[i][j] = ka[s + i] === kb[s + j] ? table[i + 1][j + 1] + 1 : Math.max(table[i + 1][j], table[i][j + 1]);
      }
    }
    let i = 0;
    let j = 0;
    while (i < n && j < m) {
      if (ka[s + i] === kb[s + j]) {
        pairs.push([s + i, s + j]);
        i += 1;
        j += 1;
      } else if (table[i + 1][j] >= table[i][j + 1]) i += 1;
      else j += 1;
    }
  }
  for (let k = e; k > 0; k -= 1) pairs.push([ka.length - k, kb.length - k]);
  return pairs;
}

function rebreak(aLines, bLines) {
  if (aLines.length <= bLines.length) return bLines;
  let rest = bLines.join('\n');
  const head = [];
  const tail = [];
  while (head.length + tail.length + rest.split('\n').length < aLines.length) {
    const front = aLines[head.length].trimStart();
    const at = rest.trimStart();
    if (front && at.startsWith(`${front} `)) {
      head.push(aLines[head.length]);
      rest = leadingSpace(aLines[head.length]) + at.slice(front.length + 1);
      continue;
    }
    const back = aLines[aLines.length - 1 - tail.length].trimStart();
    if (back && rest.endsWith(` ${back}`)) {
      tail.unshift(aLines[aLines.length - 1 - tail.length]);
      rest = rest.slice(0, -(back.length + 1));
      continue;
    }
    break;
  }
  return [...head, ...rest.split('\n'), ...tail];
}

function mergeLines(original, rendered, key, loose) {
  const a = original.split('\n');
  const b = rendered.split('\n');
  const pairs = matchedLines(a.map(key), b.map(key));
  const out = [];
  let i = 0;
  let j = 0;
  for (const [pi, pj] of [...pairs, [a.length, b.length]]) {
    let gap = b.slice(j, pj);
    const aGap = a.slice(i, pi);
    if (loose && gap.length && aGap.length) {
      gap = rebreak(aGap, gap);
      if (gap.length === aGap.length) gap = gap.map((line, k) => leadingSpace(aGap[k]) + line.trimStart());
    }
    out.push(...gap);
    if (pi < a.length) out.push(a[pi]);
    i = pi + 1;
    j = pj + 1;
  }
  return out.join('\n');
}

function indentContinuation(text) {
  const marker = text.match(MARKER_WITH_SPACE);
  if (!marker) return text;
  const pad = ' '.repeat(marker[0].length);
  return text.split('\n').map((line, i) => (i > 0 && line && indentOf(line) === 0 ? pad + line : line)).join('\n');
}

function splitListGroup(group, schema) {
  if (group.nodes.length < 2 || !group.nodes.every((node) => LIST_TYPES.has(node.type))) return [group];
  const chunks = listChunks(group.body);
  const counts = group.nodes.map((node) => schema.nodeFromJSON(node).childCount);
  if (chunks.length !== counts.reduce((a, b) => a + b, 0)) return [group];
  let at = 0;
  return group.nodes.map((node, i) => {
    const own = chunks.slice(at, at + counts[i]);
    at += counts[i];
    const body = own.map((chunk, k) => chunk.body + (k < own.length - 1 ? chunk.sep : '')).join('');
    const sep = i < group.nodes.length - 1 ? own[own.length - 1].sep : group.sep;
    return { nodes: [node], body, sep, token: group.token };
  });
}

function provisionalMarker(context) {
  if (context?.parentType !== 'orderedList') return '- ';
  const start = Number(context.meta?.parentAttrs?.start) || 1;
  return `${start + (context.index || 0)}. `;
}

function inferMarker(previous, following, listType) {
  const found = (previous ?? following ?? '').match(LIST_MARKER);
  if (!found) return null;
  const neighbour = found[1];
  const lead = found[0].slice(0, found[0].length - neighbour.length);
  const numbered = neighbour.match(/^(\d+)([.)])$/);
  if (numbered && listType === 'orderedList') {
    const n = Number(numbered[1]) + (previous !== undefined ? 1 : -1);
    return n >= 0 ? `${lead}${n}${numbered[2]} ` : null;
  }
  if (!numbered && listType !== 'orderedList') return `${lead}${neighbour} `;
  return null;
}
