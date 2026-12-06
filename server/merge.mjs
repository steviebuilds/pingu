const MAX_CELLS = 16_000_000;

function lcsMatch(a, b) {
  const match = new Array(a.length).fill(-1);
  let start = 0;
  while (start < a.length && start < b.length && a[start] === b[start]) {
    match[start] = start;
    start++;
  }
  let endA = a.length;
  let endB = b.length;
  while (endA > start && endB > start && a[endA - 1] === b[endB - 1]) {
    endA--;
    endB--;
    match[endA] = endB;
  }
  const n = endA - start;
  const m = endB - start;
  if (!n || !m) return match;
  if ((n + 1) * (m + 1) > MAX_CELLS) return null;
  const width = m + 1;
  const table = new Uint32Array((n + 1) * width);
  for (let i = n - 1; i >= 0; i--) {
    for (let j = m - 1; j >= 0; j--) {
      table[i * width + j] = a[start + i] === b[start + j] ? table[(i + 1) * width + j + 1] + 1 : Math.max(table[(i + 1) * width + j], table[i * width + j + 1]);
    }
  }
  let i = 0;
  let j = 0;
  while (i < n && j < m) {
    if (a[start + i] === b[start + j]) match[start + i++] = start + j++;
    else if (table[(i + 1) * width + j] >= table[i * width + j + 1]) i++;
    else j++;
  }
  return match;
}

const same = (x, y) => x.length === y.length && x.every((line, i) => line === y[i]);

export function merge3(base, ours, theirs) {
  if (ours === theirs) return ours;
  if (ours === base) return theirs;
  if (theirs === base) return ours;
  const [b, o, t] = [base, ours, theirs].map((text) => text.split('\n'));
  const toOurs = lcsMatch(b, o);
  const toTheirs = lcsMatch(b, t);
  if (!toOurs || !toTheirs) return null;
  const out = [];
  let [pb, po, pt] = [0, 0, 0];
  const chunk = (nb, no, nt) => {
    const [cb, co, ct] = [b.slice(pb, nb), o.slice(po, no), t.slice(pt, nt)];
    if (same(co, cb)) out.push(...ct);
    else if (same(ct, cb) || same(co, ct)) out.push(...co);
    else return false;
    return true;
  };
  for (let i = 0; i <= b.length; i++) {
    const anchored = i === b.length || (toOurs[i] >= 0 && toTheirs[i] >= 0);
    if (!anchored) continue;
    const [no, nt] = i === b.length ? [o.length, t.length] : [toOurs[i], toTheirs[i]];
    if (!chunk(i, no, nt)) return null;
    if (i < b.length) out.push(b[i]);
    [pb, po, pt] = [i + 1, no + 1, nt + 1];
  }
  return out.join('\n');
}
