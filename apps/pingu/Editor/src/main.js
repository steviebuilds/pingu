import { Editor, createDocument } from '@tiptap/core';
import { EditorState, TextSelection } from '@tiptap/pm/state';
import { StepMap } from '@tiptap/pm/transform';
import { editorExtensions, attachMarkdown, sameContent } from './markdown.js';

const CHANGE_DEBOUNCE_MS = 300;
const SET_CONTENT_META = 'pinguSetContent';

function post(message) {
  const handler = window.webkit?.messageHandlers?.pinguEditor;
  if (!handler) return;
  try {
    handler.postMessage(message);
  } catch {
    return;
  }
}

const editor = new Editor({
  element: document.getElementById('editor'),
  extensions: editorExtensions(),
  editable: false,
  editorProps: {
    attributes: { spellcheck: 'true', autocorrect: 'on', autocapitalize: 'sentences', role: 'textbox', 'aria-multiline': 'true' },
  },
  onUpdate: ({ transaction }) => {
    if (transaction.getMeta(SET_CONTENT_META)) return;
    scheduleChanged();
  },
  onFocus: () => post({ type: 'focus', focused: true }),
  onBlur: () => post({ type: 'focus', focused: false }),
});

const markdown = attachMarkdown(editor);
let pendingTimer = null;
let lastReported = '';
let seq = 0;
let currentVersion = null;

function cancelPending() {
  if (pendingTimer === null) return;
  clearTimeout(pendingTimer);
  pendingTimer = null;
}

function emitChanged() {
  pendingTimer = null;
  const text = markdown.serialize();
  if (text === lastReported) return;
  lastReported = text;
  seq += 1;
  post({ type: 'changed', markdown: text, seq });
}

function reportNow() {
  cancelPending();
  emitChanged();
  return { markdown: lastReported, seq };
}

function scheduleChanged() {
  cancelPending();
  pendingTimer = setTimeout(emitChanged, CHANGE_DEBOUNCE_MS);
}

function clampedSelection(doc, anchor, head) {
  const max = doc.content.size;
  const clamp = (pos) => Math.max(0, Math.min(pos, max));
  return TextSelection.between(doc.resolve(clamp(anchor)), doc.resolve(clamp(head)));
}

function lastTextblockEnd(doc) {
  let end = null;
  doc.descendants((node, pos) => {
    if (node.isTextblock && node.type.name !== 'codeBlock' && node.content.size > 0) end = pos + node.nodeSize - 1;
    return true;
  });
  return end;
}

function diffRange(a, b) {
  const start = a.content.findDiffStart(b.content);
  if (start === null) return null;
  let { a: endA, b: endB } = a.content.findDiffEnd(b.content);
  const overlap = start - Math.min(endA, endB);
  if (overlap > 0) {
    endA += overlap;
    endB += overlap;
  }
  return { start, endA, endB };
}

function blockStart(doc, pos) {
  const $pos = doc.resolve(pos);
  return $pos.depth ? $pos.before(1) : pos;
}

function blockEnd(doc, pos) {
  const $pos = doc.resolve(pos);
  return $pos.depth ? $pos.after(1) : pos;
}

function wholeBlocks(live, next, change) {
  const before = change.from - blockStart(live, change.from);
  const after = blockEnd(live, change.to) - change.to;
  const sliceFrom = change.sliceFrom - before;
  const sliceTo = change.sliceTo + after;
  if (sliceFrom < 0 || sliceTo > next.content.size) return null;
  if (!live.slice(change.from - before, change.from).eq(next.slice(sliceFrom, change.sliceFrom))) return null;
  if (!live.slice(change.to, change.to + after).eq(next.slice(change.sliceTo, sliceTo))) return null;
  return { from: change.from - before, to: change.to + after, sliceFrom, sliceTo };
}

function directBlocks(live, next) {
  const range = diffRange(live, next);
  if (!range) return null;
  const from = blockStart(live, range.start);
  const grow = blockEnd(live, range.endA) - range.endA;
  return { from, to: range.endA + grow, sliceFrom: from, sliceTo: range.endB + grow };
}

function adoptSourceAttrs(tr, doc) {
  const blocks = (node) => {
    const out = [];
    node.forEach((child, offset) => {
      if (child.type.name !== 'paragraph' || child.content.size) out.push({ child, offset });
    });
    return out;
  };
  const visit = (a, b, pos) => {
    if (a.type !== b.type || a.childCount !== b.childCount) return;
    if (!a.hasMarkup(b.type, b.attrs, a.marks)) tr.setNodeMarkup(pos, undefined, b.attrs);
    a.forEach((child, offset, i) => visit(child, b.child(i), pos + 1 + offset));
  };
  const ours = blocks(tr.doc);
  const theirs = blocks(doc);
  if (ours.length === theirs.length) ours.forEach(({ child, offset }, i) => visit(child, theirs[i].child, offset));
}

function liveChange(live, next) {
  const direct = diffRange(live, next);
  if (!direct) return null;
  const fallback = { from: direct.start, to: direct.endA, sliceFrom: direct.start, sliceTo: direct.endB };
  let reported;
  try {
    reported = createDocument(markdown.parse(lastReported, { keep: false }), editor.schema, undefined, { errorOnInvalidContent: false });
  } catch {
    return fallback;
  }
  const server = diffRange(reported, next);
  if (!server) return null;
  const unsent = diffRange(live, reported);
  const plain = { from: server.start, to: server.endA, sliceFrom: server.start, sliceTo: server.endB };
  if (!unsent || server.endA <= unsent.start) return plain;
  if (server.start >= unsent.endB) {
    const shift = unsent.endA - unsent.endB;
    return { ...plain, from: server.start + shift, to: server.endA + shift };
  }
  return fallback;
}

function liveUpdate(state, doc) {
  const live = state.doc;
  let tr = state.tr;
  const change = liveChange(live, doc);
  const range = change && (wholeBlocks(live, doc, change) ?? directBlocks(live, doc));
  if (range) tr.replace(range.from, range.to, doc.slice(range.sliceFrom, range.sliceTo));
  if (!sameContent(tr.doc, doc)) tr = state.tr.replaceWith(0, live.content.size, doc.content);
  const moved = diffRange(live, tr.doc);
  const map = moved ? new StepMap([moved.start, moved.endA - moved.start, moved.endB - moved.start]) : StepMap.empty;
  const anchor = map.map(state.selection.anchor);
  const head = map.map(state.selection.head);
  adoptSourceAttrs(tr, doc);
  return tr.setSelection(clampedSelection(tr.doc, anchor, head));
}

window.pinguEditor = {
  setContent(text, version, opts = {}) {
    const expectSeq = opts?.expectSeq;
    if (typeof expectSeq === 'number' && (pendingTimer !== null || seq !== expectSeq || markdown.serialize() !== lastReported)) {
      return { ok: false, ...reportNow() };
    }
    cancelPending();
    const source = String(text ?? '');
    currentVersion = version ?? null;
    const doc = createDocument(markdown.parse(source), editor.schema, undefined, { errorOnInvalidContent: false });
    const { state, view } = editor;
    if (opts?.preserveCursor) {
      const tr = liveUpdate(state, doc);
      tr.setMeta('addToHistory', false).setMeta('preventUpdate', true).setMeta(SET_CONTENT_META, true);
      view.dispatch(tr);
    } else {
      view.updateState(EditorState.create({ doc, plugins: state.plugins, selection: TextSelection.atStart(doc) }));
    }
    lastReported = markdown.serialize();
    seq += 1;
    if (!editor.isEditable) editor.setEditable(true, false);
    return { ok: true, markdown: lastReported, seq };
  },
  getMarkdown() {
    return markdown.serialize();
  },
  report() {
    return reportNow();
  },
  getVersion() {
    return currentVersion;
  },
  flush() {
    if (pendingTimer === null) return;
    cancelPending();
    emitChanged();
  },
  focus() {
    editor.commands.focus();
  },
  setEditable(editable) {
    editor.setEditable(Boolean(editable), false);
  },
  debugInsert(text) {
    const { state, view } = editor;
    const value = String(text ?? '');
    const end = lastTextblockEnd(state.doc);
    let tr;
    if (end === null) {
      const paragraph = state.schema.nodes.paragraph.create(null, value ? state.schema.text(value) : null);
      tr = state.tr.insert(state.doc.content.size, paragraph);
      tr.setSelection(TextSelection.atEnd(tr.doc));
    } else {
      tr = state.tr.insertText(value, end);
      tr.setSelection(TextSelection.create(tr.doc, end + value.length));
    }
    view.dispatch(tr.scrollIntoView());
  },
};

post({ type: 'ready' });
