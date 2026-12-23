// Search engine: turns a query + options into a matcher that runs page by page.
// Pure functions, no DOM, so it can be tested on its own.

const W = '[\\p{L}\\p{N}_]';
const MAX_PER_TERM = 4000;

export const MODES = {
  any: { label: 'Any word', hint: 'Pages containing any of the words' },
  all: { label: 'All words', hint: 'Pages containing every word, in any order' },
  phrase: { label: 'Exact phrase', hint: 'The words together, in this order' },
  near: { label: 'Near', hint: 'All words within a few words of each other' },
  boolean: { label: 'Boolean', hint: 'AND, OR, NOT and (parentheses)' },
};

const escapeRe = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

function normalizeQuery(q) {
  // (page text is stored NFKC: an accented word pasted from a Mac, or a ligature, has to be written the same way)
  return q.normalize('NFKC').replace(/[“”„]/g, '"').replace(/\u00a0/g, ' ');
}

// every dash a document might be set with: typing a plain - finds them all
const DASHES = /[-‐‑‒–—−]/g;
// One literal piece of a term -> regex source, tolerant of curly quotes and dash styles.
function pieceSource(p) {
  return escapeRe(p).replace(/['’‘]/g, "['’‘]").replace(/"/g, '["“”]').replace(DASHES, '[-‐‑‒–—−]');
}

function termSource(raw, wholeWord) {
  const words = raw.trim().split(/\s+/).filter(Boolean);
  const src = words
    .map((w) => w.split('*').map(pieceSource).join(`${W}*`))
    .join('\\s+');
  if (!src) return null;
  return wholeWord ? `(?<!${W})(?:${src})(?!${W})` : src;
}

function makeTerm(label, source, opts, neg = false) {
  // (plain ASCII patterns don't need the slower Unicode mode)
  const u = /[^\x00-\x7f‘’“”‐‑‒–—−]|\\p/.test(source) ? 'u' : '';
  // for the iPhone's own matcher: the words, each split at its wildcards
  const words = label.trim().split(/\s+/).filter(Boolean).map((w) => w.split('*'));
  return { label, src: source, re: new RegExp(source, 'g' + u + (opts.matchCase ? '' : 'i')), neg, words };
}
// ---------- page signatures ----------
// A 1 KB fingerprint of each page: one bit for every run of three letters or digits on it. A search first checks
// the fingerprints: a page missing any run a word needs can't match, so it's never read. That leaves a handful of
// pages for most searches, however big the library. (The iPhone keeps the same fingerprints in its database: the
// two have to be worked out identically, see ISTextStore.swift.)
export const SIG_BYTES = 1024;
const CODE = new Int8Array(0x10000).fill(-1); // a-z → 0-25 (either case), 0-9 → 26-35
for (let i = 0; i < 26; i++) CODE[65 + i] = CODE[97 + i] = i;
for (let i = 0; i < 10; i++) CODE[48 + i] = 26 + i;
CODE[0x212a] = 10; CODE[0x17f] = 18; // the Kelvin sign and long s match k and s
const sigBit = (a, b, c) => Math.imul(a * 1296 + b * 36 + c, 0x9e3779b1) >>> 19;
export function addSig(text, out, at) {
  let a = -1, b = -1;
  for (let i = 0; i < text.length; i++) {
    const c = CODE[text.charCodeAt(i)];
    if (a >= 0 && b >= 0 && c >= 0) { const h = sigBit(a, b, c); out[at + (h >> 3)] |= 1 << (h & 7); }
    a = b; b = c;
  }
}
/** The bits a page must have for a term to be on it. */
function termBits(label) {
  const bits = new Set();
  for (const w of label.split(/[\s*]+/)) {
    let a = -1, b = -1;
    for (let i = 0; i < w.length; i++) {
      const c = CODE[w.charCodeAt(i)];
      if (a >= 0 && b >= 0 && c >= 0) bits.add(sigBit(a, b, c));
      a = b; b = c;
    }
  }
  return [...bits];
}
/** (signatures, offset) → whether that page could match; null when the query can't be narrowed at all. */
function sieve(mode, terms, ast) {
  const T = terms.map((t) => (t.bits.length ? t.bits : null));
  const has = (bits, sig, at) => { for (const h of bits) if (!(sig[at + (h >> 3)] & (1 << (h & 7)))) return false; return true; };
  if (mode === 'boolean') {
    const can = (n) => (n.type === 'term' ? !!T[n.idx] : n.type === 'and' ? n.kids.some(can) : n.type === 'or' ? n.kids.every(can) : false);
    if (!can(ast)) return null;
    const ok = (n, s, at) => (n.type === 'term' ? !T[n.idx] || has(T[n.idx], s, at) : n.type === 'and' ? n.kids.every((k) => ok(k, s, at)) : n.type === 'or' ? n.kids.some((k) => ok(k, s, at)) : true);
    return (s, at) => ok(ast, s, at);
  }
  const pos = terms.map((t, i) => (t.neg ? null : T[i])).filter((_, i) => !terms[i].neg);
  if (mode === 'any' || mode === 'phrase') return pos.every(Boolean) ? (s, at) => pos.some((b) => has(b, s, at)) : null;
  const need = pos.filter(Boolean);
  return need.length ? (s, at) => need.every((b) => has(b, s, at)) : null;
}

// "quoted phrases", plain words and -exclusions
function splitTerms(q) {
  const out = [];
  const re = /(-?)"([^"]*)"?|(\S+)/g;
  let m;
  while ((m = re.exec(q))) {
    if (m[2] !== undefined) {
      if (m[2].trim()) out.push({ text: m[2].trim(), neg: m[1] === '-' });
    } else {
      let t = m[3];
      let neg = false;
      if (t.length > 1 && t[0] === '-') { neg = true; t = t.slice(1); }
      if (t.replace(/\*/g, '')) out.push({ text: t, neg });
    }
  }
  // de-duplicate
  const seen = new Set();
  return out.filter((t) => {
    const k = (t.neg ? '-' : '') + t.text.toLowerCase();
    if (seen.has(k)) return false;
    seen.add(k);
    return true;
  });
}

// ---------- Boolean parser ----------
function tokenizeBoolean(q) {
  const toks = [];
  const re = /\s*(\(|\)|-?"[^"]*"?|[^\s()]+)/g;
  let m;
  while ((m = re.exec(q))) {
    const t = m[1];
    const up = t.toUpperCase();
    if (t === '(' || t === ')') toks.push({ k: t });
    else if (up === 'AND' || t === '&&' || t === '&') toks.push({ k: 'AND' });
    else if (up === 'OR' || t === '||' || t === '|') toks.push({ k: 'OR' });
    else if (up === 'NOT' || t === '!') toks.push({ k: 'NOT' });
    else {
      let neg = false;
      let s = t;
      if (s.length > 1 && s[0] === '-') { neg = true; s = s.slice(1); }
      if (s[0] === '"') s = s.replace(/^"|"$/g, '');
      if (!s.trim()) continue;
      if (neg) toks.push({ k: 'NOT' });
      toks.push({ k: 'TERM', text: s.trim() });
    }
  }
  return toks;
}

function parseBoolean(q) {
  const toks = tokenizeBoolean(q);
  const terms = [];
  const termIndex = new Map();
  let i = 0;
  const peek = () => toks[i];
  const termNode = (text, polarity) => {
    const key = text.toLowerCase();
    if (!termIndex.has(key)) { termIndex.set(key, terms.length); terms.push({ text, pos: false }); }
    const idx = termIndex.get(key);
    if (polarity) terms[idx].pos = true;
    return { type: 'term', idx };
  };
  function parseOr(pol) {
    const kids = [parseAnd(pol)];
    while (peek() && peek().k === 'OR') { i++; kids.push(parseAnd(pol)); }
    return kids.length === 1 ? kids[0] : { type: 'or', kids };
  }
  function parseAnd(pol) {
    const kids = [parseNot(pol)];
    while (peek() && peek().k !== 'OR' && peek().k !== ')') {
      if (peek().k === 'AND') i++;
      if (!peek() || peek().k === 'OR' || peek().k === ')') break;
      kids.push(parseNot(pol));
    }
    return kids.length === 1 ? kids[0] : { type: 'and', kids };
  }
  function parseNot(pol) {
    if (peek() && peek().k === 'NOT') { i++; return { type: 'not', kid: parseNot(!pol) }; }
    return parseAtom(pol);
  }
  function parseAtom(pol) {
    const t = peek();
    if (!t) throw new Error('Query ends too early');
    if (t.k === '(') {
      i++;
      const n = parseOr(pol);
      if (peek() && peek().k === ')') i++;
      return n;
    }
    if (t.k === 'TERM') { i++; return termNode(t.text, pol); }
    throw new Error(`Unexpected “${t.k === ')' ? ')' : t.k}”`);
  }
  if (!toks.length) return null;
  const ast = parseOr(true);
  while (i < toks.length) {
    // stray tokens such as unmatched ')' — tolerate by AND-ing what follows
    if (peek().k === ')') { i++; continue; }
    const rest = parseOr(true);
    return { ast: { type: 'and', kids: [ast, rest] }, terms };
  }
  return { ast, terms };
}

function evalAst(n, present) {
  switch (n.type) {
    case 'term': return present[n.idx];
    case 'and': return n.kids.every((k) => evalAst(k, present));
    case 'or': return n.kids.some((k) => evalAst(k, present));
    case 'not': return !evalAst(n.kid, present);
  }
  return false;
}

// ---------- matching helpers ----------
function findAll(re, text) {
  const out = [];
  re.lastIndex = 0;
  let m;
  while ((m = re.exec(text))) {
    if (m[0].length === 0) { re.lastIndex++; continue; }
    out.push([m.index, m.index + m[0].length]);
    if (out.length >= MAX_PER_TERM) break;
  }
  return out;
}

const WORD_RE = /[\p{L}\p{N}_]+/gu;
function wordStarts(text) {
  const starts = [];
  WORD_RE.lastIndex = 0;
  let m;
  while ((m = WORD_RE.exec(text))) starts.push(m.index);
  return starts;
}
function wordAt(starts, off) {
  let lo = 0, hi = starts.length - 1, ans = 0;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    if (starts[mid] <= off) { ans = mid; lo = mid + 1; } else hi = mid - 1;
  }
  return ans;
}
function hasWithin(sortedWords, w, dist) {
  let lo = 0, hi = sortedWords.length - 1;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    const v = sortedWords[mid];
    if (v < w - dist) lo = mid + 1;
    else if (v > w + dist) hi = mid - 1;
    else return true;
  }
  return false;
}

function mergeRanges(ranges) {
  ranges.sort((a, b) => a[0] - b[0] || b[1] - a[1]);
  const out = [];
  let end = -1;
  for (const r of ranges) {
    if (r[0] >= end) { out.push(r); end = r[1]; }
  }
  return out;
}

/**
 * compile(query, opts) -> matcher | {error} | null
 * opts: { mode, matchCase, wholeWord, near }
 * matcher.match(text) -> ranges [[start, end, termIdx], ...] if the page is a hit, else null
 * matcher.soft(text)  -> every positive-term range (for pages shown that aren't hits)
 */
export function compile(rawQuery, opts) {
  const query = normalizeQuery(rawQuery || '').trim();
  if (!query) return null;
  const mode = opts.mode || 'all';
  let terms = [];
  let ast = null;

  try {
    if (mode === 'phrase') {
      const src = termSource(query.replace(/"/g, ''), opts.wholeWord);
      if (!src) return null;
      terms = [makeTerm(query.replace(/"/g, ''), src, opts)];
    } else if (mode === 'boolean') {
      const parsed = parseBoolean(query);
      if (!parsed) return null;
      ast = parsed.ast;
      terms = parsed.terms.map((t) => {
        const src = termSource(t.text, opts.wholeWord);
        return makeTerm(t.text, src, opts, !t.pos);
      });
    } else {
      const parts = splitTerms(query);
      for (const p of parts) {
        const src = termSource(p.text, opts.wholeWord);
        if (src) terms.push(makeTerm(p.text, src, opts, p.neg));
      }
    }
  } catch (e) {
    return { error: e.message.replace(/^Invalid regular expression: /, '').replace(/^\/.*\/[a-z]*: /, '') };
  }

  if (!terms.length) return null;
  const posIdx = terms.map((t, i) => (t.neg ? -1 : i)).filter((i) => i >= 0);
  const negIdx = terms.map((t, i) => (t.neg ? i : -1)).filter((i) => i >= 0);
  if (!posIdx.length && mode !== 'boolean') return { error: 'Add at least one word to look for' };

  const dist = Math.max(1, Number(opts.near) || 8);
  // colour slots only for positive terms
  let slot = 0;
  for (const t of terms) { t.color = t.neg ? -1 : slot++ % 6; t.bits = termBits(t.label); }

  function match(text) {
    if (!text) return null;
    const hits = new Array(terms.length);
    const get = (i) => (hits[i] ??= findAll(terms[i].re, text));

    if (mode === 'boolean') {
      const present = terms.map((_, i) => get(i).length > 0);
      if (!evalAst(ast, present)) return null;
    } else {
      for (const i of negIdx) if (get(i).length) return null;
      if (mode === 'any' || mode === 'phrase') {
        if (!posIdx.some((i) => get(i).length)) return null;
      } else {
        for (const i of posIdx) if (!get(i).length) return null; // all + near
      }
    }

    let ranges = [];
    if (mode === 'near' && posIdx.length > 1) {
      const starts = wordStarts(text);
      const words = posIdx.map((i) => get(i).map((r) => wordAt(starts, r[0])));
      posIdx.forEach((ti, k) => {
        get(ti).forEach((r, j) => {
          const w = words[k][j];
          const ok = words.every((ws, k2) => k2 === k || hasWithin(ws, w, dist));
          if (ok) ranges.push([r[0], r[1], terms[ti].color]);
        });
      });
      if (!ranges.length) return null;
    } else {
      for (const i of posIdx) for (const r of get(i)) ranges.push([r[0], r[1], terms[i].color]);
      if (!ranges.length) {
        // boolean query satisfied purely by NOT — page counts, nothing to highlight
        return mode === 'boolean' ? [] : null;
      }
    }
    return mergeRanges(ranges);
  }

  function soft(text) {
    if (!text) return [];
    const ranges = [];
    for (const i of posIdx) for (const r of findAll(terms[i].re, text)) ranges.push([r[0], r[1], terms[i].color]);
    return mergeRanges(ranges);
  }

  // how many hits a page has, without listing them (only when that's cheap to know: one plain term)
  const lone = mode !== 'near' && mode !== 'boolean' && posIdx.length === 1 && !negIdx.length ? terms[posIdx[0]].re : null;
  function count(text) {
    if (!lone) return match(text)?.length || 0;
    let n = 0;
    lone.lastIndex = 0;
    for (let m; n < MAX_PER_TERM && (m = lone.exec(text));) { if (m[0].length) n++; else lone.lastIndex++; }
    return n;
  }

  return {
    mode,
    count,
    sieve: sieve(mode, terms, ast),
    terms: terms.map((t) => ({ label: t.label, neg: t.neg, color: t.color })),
    match,
    soft,
    // the same query for another engine to run (the iPhone's text index): patterns and how to combine them
    plan: { mode, dist, matchCase: !!opts.matchCase, whole: !!opts.wholeWord, ast, terms: terms.map((t) => ({ src: t.src, neg: t.neg, color: t.color, bits: t.bits, words: t.words })) },
  };
}

// ---------- where on the page ----------
// Keep only the hits in one kind of text: headings, captions, or the ordinary text between them.
// marks: [kind, start, end, …] for the page (kind 1 a heading, 2 a caption); null when it has none.
export const WHERE = {
  any: { label: 'Anywhere', short: '' },
  heads: { label: 'Headings', short: 'Headings', kind: 1 },
  captions: { label: 'Captions', short: 'Captions', kind: 2 },
  body: { label: 'Body text', short: 'Body', kind: 0 },
};
export function inWhere(ranges, marks, where) {
  const w = WHERE[where];
  if (!w || where === 'any' || !ranges) return ranges;
  const inKind = (r) => {
    if (!marks) return 0;
    for (let i = 0; i < marks.length; i += 3) if (r[0] < marks[i + 2] && r[1] > marks[i + 1]) return marks[i];
    return 0;
  };
  const out = ranges.filter((r) => inKind(r) === w.kind);
  return out.length ? out : null;
}
