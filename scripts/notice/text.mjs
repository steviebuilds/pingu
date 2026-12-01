import { createHash } from 'node:crypto';

const ENTITIES = { amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", nbsp: ' ', ndash: '–', mdash: '—', times: '×', rsquo: '’', lsquo: '‘', rdquo: '”', ldquo: '“', hellip: '…', deg: '°' };

export function decodeEntities(s) {
  return s.replace(/&(#x[0-9a-f]+|#\d+|[a-z]+);/gi, (m, e) => {
    if (e[0] === '#') {
      const code = e[1] === 'x' || e[1] === 'X' ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10);
      return Number.isFinite(code) && code >= 0 && code <= 0x10ffff ? String.fromCodePoint(code) : m;
    }
    return ENTITIES[e.toLowerCase()] ?? m;
  });
}

// htmlToText(html) → readable text, one block per line. Drops scripts, styles, SVG and
// Next.js payloads; keeps headings, paragraphs, list items and table cells as lines.
export function htmlToText(html) {
  let h = String(html);
  h = h.replace(/<!--[\s\S]*?-->/g, ' ');
  h = h.replace(/<(script|style|noscript|svg|template|head)\b[^>]*>[\s\S]*?<\/\1>/gi, ' ');
  h = h.replace(/<br\s*\/?>/gi, '\n');
  h = h.replace(/<\/(p|div|section|article|header|footer|li|tr|td|th|h[1-6]|dt|dd|figcaption|blockquote|button|a|label|option)>/gi, '\n');
  h = h.replace(/<(li)\b[^>]*>/gi, '\n- ');
  h = h.replace(/<[^>]+>/g, ' ');
  h = decodeEntities(h);
  h = h.replace(/[͏​‌‍­﻿]/g, '');
  const lines = h.split('\n').map((l) => l.replace(/[ \t\r\f\v ]+/g, ' ').trim()).filter((l) => l && l !== '-');
  // Collapse runs of identical lines (repeated nav and carousel items).
  return lines.filter((l, i) => l !== lines[i - 1]).join('\n');
}

export function normalize(s) {
  return String(s)
    .toLowerCase()
    .replace(/[‘’ʼ`]/g, "'")
    .replace(/[“”]/g, '"')
    .replace(/[‐-―−]/g, '-')
    .replace(/\s*[×x*]\s*(?=\d)/g, 'x')
    .replace(/[͏​‌‍­﻿]/g, '')
    .replace(/\s+/g, ' ')
    .trim();
}

export function sha(s, len = 16) {
  return createHash('sha256').update(String(s)).digest('hex').slice(0, len);
}

// lineDiff(before, after, { context, max }) → a unified-style diff of lines ("- " removed,
// "+ " added, "  " context), or '' when equal. Capped at `max` characters.
export function lineDiff(before, after, { context = 2, max = 6000 } = {}) {
  const a = String(before).split('\n');
  const b = String(after).split('\n');
  if (a.join('\n') === b.join('\n')) return '';
  // LCS table on lines; pages are small (hundreds of lines), so O(n·m) is fine. Guard huge inputs.
  if (a.length * b.length > 4_000_000) return `(too large to diff: ${a.length} → ${b.length} lines)\n` + b.slice(0, 200).map((l) => '+ ' + l).join('\n').slice(0, max);
  const n = a.length, m = b.length;
  const dp = Array.from({ length: n + 1 }, () => new Uint32Array(m + 1));
  for (let i = n - 1; i >= 0; i--) for (let j = m - 1; j >= 0; j--) dp[i][j] = a[i] === b[j] ? dp[i + 1][j + 1] + 1 : Math.max(dp[i + 1][j], dp[i][j + 1]);
  const ops = [];
  let i = 0, j = 0;
  while (i < n || j < m) {
    if (i < n && j < m && a[i] === b[j]) { ops.push(['  ', a[i]]); i++; j++; }
    else if (j < m && (i === n || dp[i][j + 1] >= dp[i + 1][j])) { ops.push(['+ ', b[j]]); j++; }
    else { ops.push(['- ', a[i]]); i++; }
  }
  const keep = new Array(ops.length).fill(false);
  ops.forEach(([t], k) => { if (t !== '  ') for (let d = -context; d <= context; d++) if (ops[k + d]) keep[k + d] = true; });
  const out = [];
  let skipped = false;
  ops.forEach(([t, l], k) => {
    if (keep[k]) { out.push(t + l); skipped = false; }
    else if (!skipped) { out.push('…'); skipped = true; }
  });
  const text = out.join('\n');
  return text.length > max ? text.slice(0, max) + '\n… (diff truncated)' : text;
}

// fetchPage(url, { timeoutMs }) → { url, status, text, hash, error? }. Never throws.
export async function fetchPage(url, { timeoutMs = 15000 } = {}) {
  try {
    const res = await fetch(url, {
      redirect: 'follow',
      signal: AbortSignal.timeout(timeoutMs),
      headers: { 'user-agent': 'Mozilla/5.0 (compatible; PinguNoticer/1.0)', accept: 'text/html,*/*' },
    });
    const body = await res.text();
    const text = htmlToText(body).slice(0, 200_000);
    return { url, status: res.status, text, hash: sha(text) };
  } catch (error) {
    return { url, status: 0, text: '', hash: '', error: String(error?.message ?? error) };
  }
}
