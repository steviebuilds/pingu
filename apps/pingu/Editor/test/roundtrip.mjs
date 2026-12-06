#!/usr/bin/env node
// Usage: node test/roundtrip.mjs [extra.md ...]
// Checks Markdown -> editor -> Markdown is byte-exact and idempotent for the fixtures,
// an optional real document (IDEAS_MD), every .md file under ROUNDTRIP_DIR (both read in
// place, skipped if unset or absent) and any files given on the command line. On fixtures and
// real files it also makes small edits and checks the saved Markdown changes only the edited lines.
// Every loaded and edited document must also pass the editor schema (doc.check()).
// Prints a line diff and exits 1 on any mismatch.

import { existsSync, readFileSync, readdirSync, statSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { Window } from 'happy-dom';

const window = new Window();
for (const key of ['window', 'document', 'navigator', 'Node', 'HTMLElement', 'Element', 'getComputedStyle',
  'DOMParser', 'MutationObserver', 'requestAnimationFrame', 'cancelAnimationFrame', 'Text', 'DocumentFragment',
  'Range', 'Selection', 'KeyboardEvent', 'InputEvent', 'ClipboardEvent', 'DragEvent']) {
  Object.defineProperty(globalThis, key, { value: key === 'window' ? window : window[key], configurable: true, writable: true });
}

const { Editor } = await import('@tiptap/core');
const { editorExtensions, attachMarkdown } = await import('../src/markdown.js');

const here = dirname(fileURLToPath(import.meta.url));
const ideasPath = process.env.IDEAS_MD;

const cases = [];
const fixtureDir = join(here, 'fixtures');
for (const name of readdirSync(fixtureDir).filter((n) => n.endsWith('.md')).sort()) {
  cases.push({ name: `fixtures/${name}`, text: readFileSync(join(fixtureDir, name), 'utf8'), fixture: true });
}
if (ideasPath && existsSync(ideasPath)) cases.push({ name: ideasPath, text: readFileSync(ideasPath, 'utf8') });
else if (ideasPath) console.log(`skip  ${ideasPath} (not found)`);
const corpusDir = process.env.ROUNDTRIP_DIR;
const walk = (dir) => readdirSync(dir).sort().flatMap((name) => {
  if (name.startsWith('.') || name === 'node_modules') return [];
  const path = join(dir, name);
  if (statSync(path).isDirectory()) return walk(path);
  return name.endsWith('.md') ? [path] : [];
});
if (corpusDir && existsSync(corpusDir)) {
  for (const path of walk(corpusDir)) cases.push({ name: path, text: readFileSync(path, 'utf8'), real: true });
} else if (corpusDir) console.log(`skip  ${corpusDir} (not found)`);
for (const path of process.argv.slice(2)) cases.push({ name: path, text: readFileSync(path, 'utf8'), real: true });

const inline = [
  ['no trailing newline', '# Title\n\n- a\n- b'],
  ['underscores and ids', 'id_abc123def456 and snake_case and 2x_y_z and _tail alone\n'],
  ['dollar and star', '$10k, 5 * 3, a*b, ~3k, 50% off, C# and F#\n'],
  ['angle brackets', 'a < b, c > d, x<y, ->, <-, AT&T and a & b\n'],
  ['brackets', 'See [1], [note] and [x] here.\n'],
  ['line-start lookalikes', 'Year 2026. Fine\n\n\\# not a heading\n\n2026\\. starts with a year\n'],
  ['soft breaks', 'line one\nline two\nline three\n'],
  ['hard break', 'line one  \nline two\n'],
  ['nested ordered', '1. One\n   - child\n2. Two\n'],
  ['nested tasks', '- [ ] Parent\n  - [x] Child\n- [x] Other\n'],
  ['loose list', '- one\n\n- two\n'],
  ['loose ordered', '1. one\n\n2. two\n\n3. three\n'],
  ['empty', ''],
  ['code fence no lang', '```\nplain <code> & *stars*\n```\n'],
  ['emphasis nesting', '***both*** and **bold *inner* bold**\n'],
  ['link with title', '[site](https://example.com "Example")\n'],
  ['autolink', 'Visit https://example.com today.\n'],
  ['table alignment', '| L | C | R |\n| :--- | :---: | ---: |\n| 1 | 2 | 3 |\n'],
  ['ordered numbering kept', '40. forty\n44. forty-four\n45. next\n'],
  ['single tilde', 'About ~3k users, maybe ~5k later; ~~gone~~ stays struck.\n'],
  ['image', 'Before ![logo](https://example.com/a.png "Logo") after.\n\n![alone](b.png)\n'],
  ['html comment', 'Text\n\n<!-- hidden note -->\n\nMore <!-- inline --> text\n'],
  ['raw html block', '<details>\n<summary>More</summary>\n\nInside *it*\n\n</details>\n\n<div align="center">x</div>\n'],
  ['front matter', '---\ntitle: Notes\ntags: [a, b]\n---\n\n# Heading\n'],
  ['nested fences', '````md\n```js\nconst a = 1;\n```\n````\n'],
  ['bare email and www', 'Mail someone@example.com or see www.example.com now.\n'],
  ['loose list mixed', '- one\n- two\n\n- three\n'],
  ['setext headings', 'Title\n=====\n\nSub\n---\n'],
  ['footnote', 'Claim[^1] here.\n\n[^1]: The source.\n'],
  ['reference link', 'See [the docs][docs] and [docs].\n\n[docs]: https://example.com/docs "Docs"\n'],
  ['trailing whitespace', 'line with spaces   \n\n\n\nlast line  '],
  ['star bullets and blank lines', '* a\n* b\n\n\n\n+ c\n'],
  ['indented code', 'Para\n\n    code line\n    more\n\nAfter\n'],
  ['mixed task list', '- plain\n- [ ] task\n- [x] done\n'],
  ['two image paragraphs', '![A](/a.png)\n\n![B](/b.png)\n'],
  ['tilde beside md domains', '# Round 5 (8 Nov ~01:00, short): read after SHARED.md and ROUND4.md\n'],
  ['crlf line endings', '# T\r\n\r\na\r\nb\r\n\r\n- c\r\n'],
  ['cr line endings', 'a\rb\r\rc\r'],
  ['whitespace only', '   \n'],
  ['angle destination', '[y](<a b.md>) and [z](<c(d.md>)\n'],
  ['extra table cells', '| a | b |\n|---|---|\n| x | y | z |\n'],
  ['tab-indented list', '-\ta\n-\tb\n\t- c\n'],
  ['fence after second paragraph in item', '1. Step one\n\n   Details here\n   ```\n   npm ci\n   ```\n2. Step two\n'],
  ['nested task then same top-level task', '- - [x] a b \n\nx\n\n- [x] a b\n'],
  ['nested task variants then same tasks', '1. - [ ] a b\t\n\nx\n\n- [ ] a b\n\ny\n\n*   - [x] c  \n\nz\n\n- [x] c\n\nw\n\n- [x] c\n'],
  ['deeper nested task then same top-level task', '- a\n  - b\n    - [ ] q  \n\nx\n\n- [ ] q\n\n> > - [x] r \n\ny\n\n- [x] r\n'],
  ['task child then same task in one list', '- - [x] a b \n- [x] a b\n\nx\n\n- [x] p\n  - [x] q \n\ny\n\n- [x] q\n'],
  ['nested quote and task spelled differently', '- > *a*\n\nx\n\n> _a_\n\n> - [x] b \n\ny\n\n- [x] b\n\n- - [x] _c_\n\nz\n\n* [x] *c*\n'],
  ['top-level separator then same nested pair', 'a\n\n- b\n\nx\n\n- a\n  - b\n'],
  ['separator under ordered, quote and deeper parents', 'a\n\n- b\n\nx\n\n1. a\n   - b\n\ny\n\n# h\n\np\n\nz\n\n> # h\n> p\n\nw\n\nc\n\n---\n\nv\n\n- - c\n    ***\n'],
  ['nested pairs around the same top-level pair', '- a\n  - b\n\nx\n\na\n\n- b\n\ny\n\n- a\n  - b\n'],
  ['same pair with different separators', 'a\n\n\nb\n\nx\n\na\n\nb\n\ny\n\na\n\n\n\nb\n\n# h\n\np\n\nz\n\n# h\np\n'],
];
for (const [name, text] of inline) cases.push({ name: `inline: ${name}`, text });

const editor = new Editor({ extensions: editorExtensions() });
const md = attachMarkdown(editor);

const roundTrip = (text, label) => {
  editor.commands.setContent(md.parse(text), { emitUpdate: false });
  if (label) checkSchema(label);
  return md.serialize();
};

const diff = (expected, actual) => {
  const a = expected.split('\n');
  const b = actual.split('\n');
  const lines = [];
  for (let i = 0; i < Math.max(a.length, b.length); i += 1) {
    if (a[i] !== b[i]) lines.push(`    line ${i + 1}\n      - ${JSON.stringify(a[i])}\n      + ${JSON.stringify(b[i])}`);
  }
  return lines.join('\n');
};

let failures = 0;
let schemaChecks = 0;
let schemaInvalid = 0;
function checkSchema(label, doc = editor.state.doc) {
  schemaChecks += 1;
  try {
    doc.check();
    return true;
  } catch (error) {
    schemaInvalid += 1;
    failures += 1;
    console.log(`FAIL  schema: ${label} (${String(error.message).split(':')[0]})`);
    return false;
  }
}

const roundTripCache = new Map();
for (const { name, text } of cases) {
  const once = roundTrip(text, name);
  const twice = roundTrip(once, `${name} (reloaded)`);
  const exact = once === text;
  const stable = twice === once;
  roundTripCache.set(text, exact && stable);
  if (exact && stable) {
    console.log(`ok    ${name}`);
    continue;
  }
  failures += 1;
  console.log(`FAIL  ${name}${exact ? '' : ' (not byte-exact)'}${stable ? '' : ' (not idempotent)'}`);
  if (!exact) console.log(diff(text, once));
  if (!stable) console.log(diff(once, twice));
}

const typed = 'Typed here. ';
let edits = 0;
for (const { name, text } of cases.filter((c) => !c.name.startsWith('inline: ') && !c.real)) {
  editor.commands.setContent(md.parse(text), { emitUpdate: false });
  let end = null;
  editor.state.doc.descendants((node, pos) => {
    if (node.isTextblock && node.type.name !== 'codeBlock' && node.content.size > 0) end = pos + node.nodeSize - 1;
  });
  if (end === null) continue;
  editor.view.dispatch(editor.state.tr.insertText(typed, end));
  checkSchema(`edit: ${name}`);
  const edited = md.serialize();
  const before = text.split('\n');
  const after = edited.split('\n');
  const changed = after.map((line, i) => [line, before[i]]).filter(([a, b]) => a !== b);
  edits += 1;
  const ok = after.length === before.length && changed.length === 1 && changed[0][0] === `${changed[0][1]}${typed.trimEnd()}`;
  if (ok) {
    console.log(`ok    edit: ${name}`);
    continue;
  }
  failures += 1;
  console.log(`FAIL  edit: ${name} (typing at the end changed more than its own line)`);
  console.log(diff(text, edited));
}

const firstBlockEdits = [
  ['numbered lines inside a paragraph', 'STANDING\n47. UI work\n65. Clean sites\n', 'STANDING\n47. UI work\n65. Clean sites typed\n'],
  ['setext heading', 'Title\n=====\n\nSub\n---\n', 'Title typed\n=====\n\nSub\n---\n'],
  ['reference links', 'See [the docs][docs] and [docs] and [x][].\n\n[docs]: https://example.com/docs "Docs"\n[x]: https://x.y\n', 'See [the docs][docs] and [docs] and [x][]. typed\n\n[docs]: https://example.com/docs "Docs"\n[x]: https://x.y\n'],
  ['angle autolink', 'Mail <someone@example.com> or see <https://a.b/c>.\n', 'Mail <someone@example.com> or see <https://a.b/c>. typed\n'],
  ['indented ordered list', ' 1. one\n    - nested\n 2. two\n', ' 1. one typed\n    - nested\n 2. two\n'],
  ['letter list', 'A. first\n   - sub\nB. second\n', 'A. first typed\n   - sub\nB. second\n'],
];
for (const [name, text, expected] of firstBlockEdits) {
  editor.commands.setContent(md.parse(text), { emitUpdate: false });
  let end = null;
  editor.state.doc.descendants((node, pos) => {
    if (end === null && node.isTextblock && node.content.size > 0) end = pos + node.nodeSize - 1;
  });
  editor.view.dispatch(editor.state.tr.insertText(' typed', end));
  checkSchema(`first-block edit: ${name}`);
  const edited = md.serialize();
  if (edited === expected) {
    console.log(`ok    first-block edit: ${name}`);
    continue;
  }
  failures += 1;
  console.log(`FAIL  first-block edit: ${name}`);
  console.log(diff(expected, edited));
}

const typeAfter = (text, needle, insert = 'Z') => {
  editor.commands.setContent(md.parse(text), { emitUpdate: false });
  let at = null;
  editor.state.doc.descendants((node, pos) => {
    if (at !== null || !node.isText) return;
    const i = node.text.indexOf(needle);
    if (i >= 0) at = pos + i + needle.length;
  });
  if (at === null) return null;
  editor.view.dispatch(editor.state.tr.insertText(insert, at));
  return md.serialize();
};
const splitAfter = (text, needle) => {
  editor.commands.setContent(md.parse(text), { emitUpdate: false });
  let at = null;
  editor.state.doc.descendants((node, pos) => {
    if (at !== null || !node.isText) return;
    const i = node.text.indexOf(needle);
    if (i >= 0) at = pos + i + needle.length;
  });
  editor.commands.setTextSelection(at);
  editor.commands.splitBlock();
  return md.serialize();
};

const findPos = (needle) => {
  let at = null;
  editor.state.doc.descendants((node, pos) => {
    if (at === null && node.isText && node.text.includes(needle)) at = pos + node.text.indexOf(needle);
  });
  return at;
};
const textAndMarks = (json) => {
  const out = [];
  const visit = (node) => {
    if (node.type === 'text') out.push(`${node.text}{${(node.marks || []).map((m) => `${m.type}${m.attrs?.href ? `=${m.attrs.href}` : ''}`).sort().join(',')}}`);
    (node.content || []).forEach(visit);
  };
  visit(json);
  return out.join(' ');
};
const savedIfReloadsSame = () => {
  const saved = md.serialize();
  const before = textAndMarks(editor.state.doc.toJSON());
  const check = new Editor({ extensions: editorExtensions() });
  check.commands.setContent(attachMarkdown(check).parse(saved), { emitUpdate: false });
  const after = textAndMarks(check.state.doc.toJSON());
  check.destroy();
  return before === after ? saved : `reloads differently: ${saved}\n      had    ${before}\n      reload ${after}`;
};
const markPart = (text, needle, from, length, mark, attrs) => {
  editor.commands.setContent(md.parse(text), { emitUpdate: false });
  const at = findPos(needle) + from;
  editor.view.dispatch(editor.state.tr.addMark(at, at + length, editor.schema.marks[mark].create(attrs)));
  return savedIfReloadsSame();
};
const codeOverBreak = (text, needle, from, length) => {
  editor.commands.setContent(md.parse(text), { emitUpdate: false });
  const at = findPos(needle) + from;
  editor.view.dispatch(editor.state.tr.addMark(at, at + length, editor.schema.marks.code.create()));
  const saved = md.serialize();
  const before = editor.state.doc.textContent;
  const check = new Editor({ extensions: editorExtensions() });
  const checkMd = attachMarkdown(check);
  check.commands.setContent(checkMd.parse(saved), { emitUpdate: false });
  const after = check.state.doc.textContent;
  const resaved = checkMd.serialize();
  check.destroy();
  return before === after && resaved === saved ? saved : `reloads differently: ${saved}\n      had    ${JSON.stringify(before)}\n      reload ${JSON.stringify(after)} ${JSON.stringify(resaved)}`;
};
const pasteAfter =(text, needle, html) => {
  editor.commands.setContent(md.parse(text), { emitUpdate: false });
  editor.chain().setTextSelection(findPos(needle) + needle.length).insertContent(html).run();
  return savedIfReloadsSame();
};

const itemTexts = (doc) => (doc.type.name === 'doc' && doc.childCount === 1 && doc.firstChild.type.name === 'orderedList'
  ? JSON.stringify(doc.firstChild.content.content.map((child) => child.textContent)) : `not one list: ${doc.childCount} blocks`);
const savedIfSameList = () => {
  const saved = md.serialize();
  const before = itemTexts(editor.state.doc);
  const check = new Editor({ extensions: editorExtensions() });
  check.commands.setContent(attachMarkdown(check).parse(saved), { emitUpdate: false });
  const after = itemTexts(check.state.doc);
  check.destroy();
  return before === after ? saved : `reloads differently: ${saved}\n      had    ${before}\n      reload ${after}`;
};
const pressAt = (text, needle, key, from = 0) => {
  editor.commands.setContent(md.parse(text), { emitUpdate: false });
  editor.commands.setTextSelection(findPos(needle) + from);
  const event = new window.KeyboardEvent('keydown', { key, bubbles: true, cancelable: true });
  if (!editor.view.someProp('handleKeyDown', (handle) => handle(editor.view, event))) return `${key} not handled`;
  return savedIfSameList();
};
const deleteText = (text, from, to) => {
  editor.commands.setContent(md.parse(text), { emitUpdate: false });
  editor.view.dispatch(editor.state.tr.delete(findPos(from), findPos(to) + to.length));
  return savedIfSameList();
};

const item = '1. Step one\n\n   Details here\n   ```\n   npm ci\n   ```\n2. Step two\n';
const codeItem = '1. Step one\n   ```\n   npm ci\n   ```\n';
const round5 = '# Round 5 (8 Nov ~01:00, short): read after SHARED.md and ROUND4.md\n';
const fenceStep = '1. Install the tools:\n   ```\n   make install\n   ```\n   Then check the version.\n2. Run it\n';
const markNames = (text) => {
  editor.commands.setContent(md.parse(text), { emitUpdate: false });
  const names = new Set();
  editor.state.doc.descendants((node) => node.marks.forEach((mark) => names.add(mark.type.name)));
  return [...names].sort().join(' ');
};
const targetedEdits = [
  ['fence after second paragraph in item', () => typeAfter(item, 'Step one'), '1. Step oneZ\n\n   Details here\n   ```\n   npm ci\n   ```\n2. Step two\n'],
  ['split before fence in item', () => splitAfter(item, 'Details'), '1. Step one\n\n   Details\n\n   here\n   ```\n   npm ci\n   ```\n2. Step two\n'],
  ['code in ordered item', () => typeAfter(codeItem, 'npm ci'), '1. Step one\n   ```\n   npm ciZ\n   ```\n'],
  ['code in ordered item, second edit', () => typeAfter(typeAfter(codeItem, 'npm ci'), 'npm ciZ'), '1. Step one\n   ```\n   npm ciZZ\n   ```\n'],
  ['image paragraphs', () => typeAfter('![A](/a.png)\n\nText\n\n![B](/b.png)\n', 'Text'), '![A](/a.png)\n\nTextZ\n\n![B](/b.png)\n'],
  ['bare urls with reference definitions', () => typeAfter('see https://x.com/a_b?c=1&d=2 and a_b@example.com [x][r] q\n\n[r]: /u\n', ' q'), 'see https://x.com/a_b?c=1&d=2 and a_b@example.com [x][r] qZ\n\n[r]: /u\n'],
  ['angle destination', () => typeAfter('[y](<a b.md>) q\n', ' q'), '[y](<a b.md>) qZ\n'],
  ['tab stops', () => typeAfter('-\ta\n-\tb\n\t- c\n', 'b'), '-\ta\n-\tbZ\n\t- c\n'],
  ['extra table cells', () => typeAfter('| a | b |\n|---|---|\n| x | y | z |\n', 'x'), '| a | b |\n|---|---|\n| xZ | y | z |\n'],
  ['single tilde and md domains', () => typeAfter(round5, 'short'), '# Round 5 (8 Nov ~01:00, shortZ): read after SHARED.md and ROUND4.md\n'],
  ['trailing space in inline code', () => typeAfter('see `[BLE] reach attempt ` q\n', ' q'), 'see `[BLE] reach attempt ` qZ\n'],
  ['crlf edit', () => typeAfter('a\r\nb\r\n\r\nc\r\n', 'c'), 'a\r\nb\r\n\r\ncZ\r\n'],
  ['cr edit', () => typeAfter('a\rb\r\rc\r', 'c'), 'a\rb\r\rcZ\r'],
  ['loose list item', () => typeAfter('- a\n\n- b\n\nafter\n', 'b'), '- a\n\n- bZ\n\nafter\n'],
  ['loose list under a repeated heading', () => typeAfter('## Open\n\n- a\n\n- b\n\n## Open\n\n- c\n- d\n\nend\n', 'd'), '## Open\n\n- a\n\n- b\n\n## Open\n\n- c\n- dZ\n\nend\n'],
  ['four-space nested list', () => typeAfter('- a\n    - b\n- c\n', 'b'), '- a\n    - bZ\n- c\n'],
  ['four-space nested list, outer edit', () => typeAfter('- a\n    - b\n- c\n', 'c'), '- a\n    - b\n- cZ\n'],
  ['text after a fence lands in its own item', () => typeAfter(fenceStep, 'Then'), fenceStep.replace('Then', 'ThenZ')],
  ['heading in an item', () => typeAfter('1. # Big title\n   body text\n2. two\n', 'Big'), '1. # BigZ title\n   body text\n2. two\n'],
  ['same-line nested list', () => typeAfter('1. 2. nested\n3. three\n', 'nested'), '1. 2. nestedZ\n3. three\n'],
  ['same-line nested bullet', () => typeAfter('- - inner\n- outer\n', 'inner'), '- - innerZ\n- outer\n'],
  ['quote in an item', () => typeAfter('1. > quoted\n2. two\n', 'quoted'), '1. > quotedZ\n2. two\n'],
  ['ordered task item', () => typeAfter('1. [ ] first task\n2. [x] second task\n', 'first'), '1. [ ] firstZ task\n2. [x] second task\n'],
  ['text after a thematic break in an item', () => typeAfter('1. ***\n   after text\n2. two\n', 'after'), '1. ***\n   afterZ text\n2. two\n'],
  ['fence first in an item', () => typeAfter('1. ```\n   code\n   ```\n   after text\n', 'after'), '1. ```\n   code\n   ```\n   afterZ text\n'],
  ['add an item after a fenced step', () => {
    editor.commands.setContent(md.parse(fenceStep), { emitUpdate: false });
    let at = null;
    editor.state.doc.descendants((node, pos) => {
      if (at === null && node.isText && node.text.endsWith('tools:')) at = pos + node.text.length;
    });
    editor.chain().setTextSelection(at).splitListItem('listItem').insertContent('New item').run();
    return md.serialize();
  }, fenceStep.replace('tools:\n', 'tools:\n2. New item\n')],
  ['empty task item', () => typeAfter('- [ ] \n- [ ] b\n\nend\n', 'end'), '- [ ] \n- [ ] b\n\nendZ\n'],
  ['tight ordered item keeps its marks', () => markNames('1. **bold** and `code`\n2. [link](https://example.com)\n'), 'bold code link'],
  ['bold code span', () => typeAfter('Run **`make test`** first.\n', 'make'), 'Run **`makeZ test`** first.\n'],
  ['linked code span', () => typeAfter('See [`config.json`](https://example.com/c) here.\n', 'config'), 'See [`configZ.json`](https://example.com/c) here.\n'],
  ['bold on part of a code span', () => markPart('a `abcdef` b\n', 'abcdef', 2, 2, 'bold'), 'a `ab`**`cd`**`ef` b\n'],
  ['italic on part of a code span', () => markPart('a `abcdef` b\n', 'abcdef', 2, 2, 'italic'), 'a `ab`*`cd`*`ef` b\n'],
  ['link on part of a code span', () => markPart('a `abcdef` b\n', 'abcdef', 2, 2, 'link', { href: 'https://example.com' }), 'a `ab`[`cd`](https://example.com)`ef` b\n'],
  ['bold from inside a code span to past it', () => markPart('a `abc` def\n', 'abc', 1, 5, 'bold'), 'a `a`**`bc` de**f\n'],
  ['split code span with a backtick', () => markPart('a ``p`q`` b\n', 'p`q', 2, 1, 'bold'), 'a `` p` ``**`q`** b\n'],
  ['link on a backtick in a code span', () => markPart('a ``p`q`` b\n', 'p`q', 1, 1, 'link', { href: 'https://example.com' }), 'a `p`[`` ` ``](https://example.com)`q` b\n'],
  ['pasted code with a link inside', () => pasteAfter('Start end\n', 'Start ', 'x <code>Promise&lt;<a href="https://example.com/r">Response</a>&gt;</code> y'), 'Start x `Promise<`[`Response`](https://example.com/r)`>` yend\n'],
  ['pasted code with bold inside', () => pasteAfter('Start end\n', 'Start ', 'x <code>let <b>n</b> = 1</code> y'), 'Start x `let `**`n`**` = 1` yend\n'],
  ['edit beside split code spans', () => typeAfter('`a`**`b`**`c` tail\n', 'tail'), '`a`**`b`**`c` tailZ\n'],
  ['code over a line and its line break', () => codeOverBreak('alpha\nbeta\ngamma\n', 'beta', 0, 5), 'alpha\n`beta`\ngamma\n'],
  ['code over a line break and the next line', () => codeOverBreak('alpha\nbeta\ngamma\n', 'alpha', 5, 5), 'alpha\n`beta`\ngamma\n'],
  ['code over only a line break', () => codeOverBreak('alpha\nbeta\ngamma\n', 'alpha', 5, 1), 'alpha\nbeta\ngamma\n'],
  ['code over a line and its line break in an item', () => codeOverBreak('- alpha\n  beta\n  gamma\n- two\n', 'beta', 0, 5), '- alpha\n  `beta`\n  gamma\n- two\n'],
  ['code over a line and its line break in bold', () => codeOverBreak('**alpha\nbeta\ngamma**\n', 'beta', 0, 5), '**alpha\n`beta`\ngamma**\n'],
  ['first item emptied by removing its rule', () => pressAt('1. ***\n   after text\n2. two\n', 'after', 'Backspace'), '1.\n   after text\n2. two\n'],
  ['first item emptied by lifting its quote', () => pressAt('1. > quoted line\n2. two\n', 'quoted', 'Backspace'), '1.\n   quoted line\n2. two\n'],
  ['first item heading text deleted', () => deleteText('1. # Big title\n   body\n2. two\n', 'Big', 'title'), '1.\n   body\n2. two\n'],
  ['first item emptied by lifting its nested list', () => pressAt('1. 2. nested\n3. three\n', 'nested', 'Backspace'), '1.\n2. nested\n3. three\n'],
  ['first item text deleted', () => deleteText('1. alpha\n2. beta\n', 'alpha', 'alpha'), '1.\n2. beta\n'],
  ['new empty first item', () => pressAt('1. alpha\n2. beta\n', 'alpha', 'Enter'), '0.\n1. alpha\n2. beta\n'],
  ['no links added on load', () => {
    editor.commands.setContent(md.parse(round5), { emitUpdate: false });
    let links = 0;
    editor.state.doc.descendants((node) => { if (node.marks.some((m) => m.type.name === 'link')) links += 1; });
    return String(links);
  }, '0'],
];
for (const [name, run, expected] of targetedEdits) {
  const edited = run();
  const valid = checkSchema(`targeted edit: ${name}`);
  if (edited === expected && valid) {
    console.log(`ok    targeted edit: ${name}`);
    continue;
  }
  failures += 1;
  console.log(`FAIL  targeted edit: ${name}`);
  console.log(diff(expected, String(edited)));
}

const middleDiff = (before, after) => {
  const a = before.split('\n');
  const b = after.split('\n');
  let start = 0;
  while (start < a.length && start < b.length && a[start] === b[start]) start += 1;
  let end = 0;
  while (end < a.length - start && end < b.length - start && a[a.length - 1 - end] === b[b.length - 1 - end]) end += 1;
  return { removed: a.slice(start, a.length - end), added: b.slice(start, b.length - end) };
};

const wordTarget = (doc) => {
  const found = [];
  doc.descendants((node, pos, parent) => {
    if (!node.isText || parent.type.name !== 'paragraph' || node.marks.length) return;
    const match = node.text.match(/\b[A-Za-z]{5,}\b/);
    if (match) found.push({ from: pos + match.index, to: pos + match.index + match[0].length });
  });
  return found;
};

const listItemEnd = (doc) => {
  const found = [];
  doc.descendants((node, pos) => {
    if (node.type.name !== 'listItem') return;
    const first = node.firstChild;
    if (first?.type.name === 'paragraph' && first.content.size > 0) found.push(pos + 1 + first.nodeSize - 1);
  });
  return found;
};

const SPOTS = Number(process.env.ROUNDTRIP_SPOTS || 3);
const FIXTURE_SPOTS = 16;
const spread = (found, spot, spots) => (found.length ? found[Math.floor(((spot + 0.5) / spots) * found.length)] : null);

const simulated = [
  ['change a word', (ed, spot, spots) => {
    const target = spread(wordTarget(ed.state.doc), spot, spots);
    if (!target) return null;
    ed.view.dispatch(ed.state.tr.insertText('Zebra', target.from, target.to));
    return { removed: 1, added: 1 };
  }],
  ['toggle bold', (ed, spot, spots) => {
    const target = spread(wordTarget(ed.state.doc), spot, spots);
    if (!target) return null;
    ed.view.dispatch(ed.state.tr.addMark(target.from, target.to, ed.schema.marks.bold.create()));
    return { removed: 1, added: 1 };
  }],
  ['add a list item', (ed, spot, spots) => {
    const end = spread(listItemEnd(ed.state.doc), spot, spots);
    if (end === null) return null;
    const $end = ed.state.doc.resolve(end);
    const list = $end.node($end.depth - 2);
    ed.chain().setTextSelection(end).splitListItem('listItem').insertContent('New item').run();
    return { removed: 0, added: 1, blank: list.attrs.loose ? 1 : 0 };
  }],
  ['add a paragraph at the end', (ed, spot) => {
    if (spot > 0) return null;
    const { state } = ed;
    const paragraph = state.schema.nodes.paragraph.create(null, state.schema.text('Added at the end.'));
    ed.view.dispatch(state.tr.insert(state.doc.content.size, paragraph));
    return { removed: 0, added: 2 };
  }],
];

const real = cases.filter((c) => c.real);
const tallies = () => new Map(simulated.map(([name]) => [name, { local: 0, total: 0 }]));
const locality = tallies();
const fixtureLocality = tallies();
for (const { name, text, fixture } of cases.filter((c) => c.real || c.fixture)) {
  const spots = fixture ? FIXTURE_SPOTS : SPOTS;
  for (const [label, apply] of simulated) for (let spot = 0; spot < spots; spot += 1) {
    editor.commands.setContent(md.parse(text), { emitUpdate: false });
    const limit = apply(editor, spot, spots);
    if (!limit) continue;
    const saved = md.serialize();
    checkSchema(`${label} #${spot + 1}: ${name}`);
    roundTrip(saved, `${label} #${spot + 1}: ${name} (reloaded)`);
    const { removed, added } = middleDiff(text, saved);
    const tally = (fixture ? fixtureLocality : locality).get(label);
    tally.total += 1;
    const atEnd = label === 'add a paragraph at the end' && removed.length <= 1 && added.length <= limit.added + 1;
    const blanks = added.filter((line) => /^[ \t]*$/.test(line)).length;
    const looseItem = limit.blank > 0 && removed.length <= limit.removed && blanks <= limit.blank && added.length - blanks <= limit.added;
    if ((removed.length <= limit.removed && added.length <= limit.added) || atEnd || looseItem) {
      tally.local += 1;
      continue;
    }
    failures += 1;
    console.log(`FAIL  ${label} #${spot + 1}: ${name} (-${removed.length} +${added.length} lines)`);
    for (const line of removed.slice(0, 4)) console.log(`      - ${JSON.stringify(line)}`);
    for (const line of added.slice(0, 4)) console.log(`      + ${JSON.stringify(line)}`);
  }
}

editor.destroy();

const host = document.createElement('div');
host.id = 'editor';
document.body.appendChild(host);
window.webkit = { messageHandlers: { pinguEditor: { postMessage() {} } } };
await import('../src/main.js');
const pe = window.pinguEditor;
const live = host.querySelector('.ProseMirror').editor;
const docJSON = () => {
  const blocks = live.state.doc.toJSON().content ?? [];
  while (blocks.length && blocks.at(-1).type === 'paragraph' && !blocks.at(-1).content) blocks.pop();
  return JSON.stringify(blocks);
};
const cursor = () => {
  const { $from } = live.state.selection;
  return `${$from.parent.type.name} ${JSON.stringify($from.parent.textContent)} @${$from.parentOffset}`;
};
const placeCursor = (needle) => {
  let at = null;
  live.state.doc.descendants((node, pos) => {
    if (at === null && node.isText && node.text.includes(needle)) at = pos + node.text.indexOf(needle) + needle.length;
  });
  live.commands.setTextSelection(at);
};
const liveUpdate = (before, after, prepare) => {
  let state = pe.setContent(before, 1, { preserveCursor: false });
  if (prepare) {
    prepare();
    state = pe.report();
  }
  const reply = pe.setContent(after, 2, { preserveCursor: true, expectSeq: state.seq });
  const result = { reply: reply.ok ? reply.markdown : `refused ${JSON.stringify(reply)}`, json: docJSON(), cursor: cursor() };
  pe.setContent(after, 3, { preserveCursor: false });
  result.fresh = docJSON();
  return result;
};

const notes = '# Notes\n\nFirst para.\n\nLast para.\n';
const botBlocks = ['* star one\n* star two', 'Setext Title\n============', '~~~\ntilde fence\n~~~', '    indented code',
  '|a|b|\n|-|-|\n|1|2|', 'See [docs][d].\n\n[d]: https://example.com/docs', '+ plus item\n\n+ loose plus', '1) paren one\n2) paren two'];
const botNotes = notes.replace('Last para.\n', `${botBlocks.join('\n\n')}\n\n\nLast para.\n`);
const twoTables = '| a |\n|---|\n| 1 |\n\n| b |\n|---|\n| 2 |\n';
const liveCases = [
  ['live update, then a keystroke', () => {
    const { reply } = liveUpdate(notes, botNotes);
    pe.setContent(notes, 1, { preserveCursor: false });
    const loaded = pe.report();
    pe.setContent(botNotes, 2, { preserveCursor: true, expectSeq: loaded.seq });
    pe.debugInsert('Z');
    return `${reply === botNotes} ${pe.report().markdown === botNotes.replace('Last para.\n', 'Last para.Z\n')}`;
  }, 'true true'],
  ...[
    ['row inserted mid-table', '| a | b |\n|---|---|\n| 1 | 2 |\n| 5 | 6 |\n\nAfter\n', '| a | b |\n|---|---|\n| 1 | 2 |\n| 3 | 4 |\n| 5 | 6 |\n\nAfter\n'],
    ['column deleted', '| a | b | c |\n|---|---|---|\n| 1 | 2 | 3 |\n', '| a | c |\n|---|---|\n| 1 | 3 |\n'],
    ['table inserted between two tables', twoTables, twoTables.replace('\n\n', '\n\n| c |\n|---|\n| 3 |\n\n')],
  ].map(([name, before, after]) => [`table: ${name}`, () => {
    const { reply, json, fresh } = liveUpdate(before, after);
    return `${reply === after} ${json === fresh}`;
  }, 'true true']),
  ['cursor stays in its paragraph', () => liveUpdate('One two three.\n\nLast.\n', 'One bot two three.\n\nLast.\n', () => placeCursor('two')).cursor,
    'paragraph "One bot two three." @11'],
  ['cursor stays in its table cell', () => liveUpdate('| a | b |\n|---|---|\n| 1 | 2x |\n\nLast.\n', '| a | b |\n|---|---|\n| 7 | 8 |\n| 1 | 2x |\n\nLast.\n', () => placeCursor('2x')).cursor,
    'paragraph "2x" @2'],
  ['unsent empty paragraph kept', () => {
    const { reply, cursor: at } = liveUpdate('First.\n\nLast.\n', 'First.\n\nLast, bot.\n', () => {
      placeCursor('First.');
      live.commands.splitBlock();
    });
    return `${JSON.stringify(reply)} ${at}`;
  }, '"First.\\n\\nLast, bot.\\n" paragraph "" @0'],
  ['unsent empty list item kept', () => {
    const after = '- one\n- two\n- \n\nLast, bot.\n';
    const { reply, cursor: at } = liveUpdate('- one\n- two\n\nLast.\n', after, () => {
      placeCursor('two');
      live.commands.splitListItem('listItem');
    });
    return `${reply === after} ${at}`;
  }, 'true paragraph "" @0'],
];
for (const [name, run, expected] of liveCases) {
  const got = run();
  const valid = checkSchema(`live: ${name}`, live.state.doc);
  if (got === expected && valid) {
    console.log(`ok    live: ${name}`);
    continue;
  }
  failures += 1;
  console.log(`FAIL  live: ${name}\n      want ${expected}\n      got  ${got}`);
}

const fixtureTally = [...fixtureLocality.values()].reduce((sum, { local, total }) => ({ local: sum.local + local, total: sum.total + total }), { local: 0, total: 0 });
console.log(`\nfixture edit locality: ${fixtureTally.local} of ${fixtureTally.total} edits change only the edited lines`);
if (real.length) {
  const exact = real.filter(({ text }) => roundTripCache.get(text) === true).length;
  console.log(`\nreal files: ${exact} of ${real.length} round-trip byte-exact and stable`);
  for (const [label, { local, total }] of locality) console.log(`edit locality, ${label}: ${local} of ${total} edits change only the edited lines`);
}
console.log(`\nschema: ${schemaChecks - schemaInvalid} of ${schemaChecks} documents valid`);
const total = cases.length + edits + liveCases.length;
console.log(failures ? `\n${failures} of ${total} failed` : `\nall ${cases.length} round-trips exact, ${edits} edits touch only their line, ${liveCases.length} live updates exact, ${schemaChecks} documents valid`);
process.exit(failures ? 1 : 0);
