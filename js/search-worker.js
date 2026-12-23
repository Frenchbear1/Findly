// Searching off the main thread, so typing never waits for it.
// Holds a copy of every document's page texts; answers queries in library order; drops a query the moment a newer
// one arrives (it checks between documents and every few milliseconds), so only the latest keystroke's search
// ever finishes.
import { compile, inWhere, addSig, SIG_BYTES } from './search.js';

const texts = new Map(); // docId -> page texts
const marks = new Map(); // docId -> per page headings and captions (see inWhere)
const sigs = new Map(); // docId -> the pages' signatures, one after another (see search.js)
let latest = 0;
let searching = 0;
// Hit positions are sent along up to this many; past it (a search for "the" has millions) only each page's count is,
// and the positions on a page are worked out when it's shown.
const MAX_POSITIONS = 150000;

const pause = () => new Promise((r) => setTimeout(r, 0)); // lets newer messages in

// signatures are worked out between searches, a few milliseconds at a time
const todo = new Set();
let building = false;
async function build() {
  if (building) return;
  building = true;
  while (todo.size) {
    const id = todo.values().next().value;
    todo.delete(id);
    const pages = texts.get(id);
    if (!pages) continue;
    const out = new Uint8Array(pages.length * SIG_BYTES);
    let since = performance.now();
    let n = 0;
    for (; n < pages.length; n++) {
      addSig(pages[n], out, n * SIG_BYTES);
      if (performance.now() - since > 8) {
        do await pause(); while (searching);
        if (texts.get(id) !== pages) break; // replaced or removed meanwhile
        since = performance.now();
      }
    }
    if (n === pages.length && texts.get(id) === pages) sigs.set(id, out);
  }
  building = false;
}

self.onmessage = async (e) => {
  const m = e.data;
  if (m.t === 'set') { texts.set(m.id, m.pages); sigs.delete(m.id); todo.add(m.id); build(); return; }
  if (m.t === 'marks') { if (m.marks) marks.set(m.id, m.marks); else marks.delete(m.id); return; }
  if (m.t === 'del') { texts.delete(m.id); marks.delete(m.id); sigs.delete(m.id); todo.delete(m.id); return; }
  if (m.t === 'clear') { texts.clear(); marks.clear(); sigs.clear(); todo.clear(); return; }
  if (m.t === 'stop') { latest = m.qid; return; } // nobody is waiting for the search any more
  if (m.t !== 'q') return;
  latest = m.qid;
  searching++;
  try { await search(m); } finally { searching--; }
};

async function search(m) {
  const qid = m.qid;
  const matcher = compile(m.query, m.opts);
  if (!matcher || matcher.error) { self.postMessage({ t: 'r', qid, docs: [] }); return; }
  const out = [];
  const transfer = [];
  const where = m.opts.where && m.opts.where !== 'any' ? m.opts.where : null;
  let since = performance.now();
  let total = 0;
  let checked = 0;
  for (const id of m.ids) {
    const pages = texts.get(id);
    if (!pages) continue;
    const sig = matcher.sieve ? sigs.get(id) : null;
    const dm = where ? marks.get(id) : null;
    const ns = [];
    const counts = [];
    let data = total < MAX_POSITIONS ? [] : null;
    let hits = 0;
    for (let n = 0; n < pages.length; n++) {
      if (sig && !matcher.sieve(sig, n * SIG_BYTES)) continue;
      if (!data && !where) {
        const c = matcher.count(pages[n]);
        if (c || (matcher.mode === 'boolean' && matcher.match(pages[n]))) { ns.push(n); counts.push(c); hits += c; }
      } else {
        let r = matcher.match(pages[n]);
        if (r && where) r = inWhere(r, dm?.[n] || null, where);
        if (r) {
          ns.push(n);
          counts.push(r.length);
          hits += r.length;
          if (data) for (const x of r) data.push(x[0], x[1], x[2]);
          if (data && total + hits > MAX_POSITIONS) data = null;
        }
      }
      if (++checked % 16 === 0 && performance.now() - since > 8) {
        await pause();
        if (latest !== qid) return; // a newer search took over
        since = performance.now();
      }
    }
    total += hits;
    if (ns.length) {
      const d = { id, ns: Int32Array.from(ns), counts: Int32Array.from(counts), data: data ? Int32Array.from(data) : null };
      transfer.push(d.ns.buffer, d.counts.buffer);
      if (d.data) transfer.push(d.data.buffer);
      out.push(d);
    }
  }
  if (latest !== qid) return;
  self.postMessage({ t: 'r', qid, docs: out }, transfer);
}
