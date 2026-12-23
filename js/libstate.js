// Keeping folders and the order of documents the same on every device (iCloud sync).
//
// They travel in one small file next to the documents (.findly/library.json). Everything about a folder or a
// document's place (which folder, what order, whether it's ticked) carries the time it was last changed; two versions
// are put together piece by piece, the later change winning. So a change made on one device can't be undone by
// another that hadn't heard of it yet (ticking documents on an iPad doesn't put back the order from before you
// rearranged them on the phone), and when iCloud keeps only one of two files saved at the same moment, the other
// device's changes go back in the next time it looks. Before, whichever device saved last replaced the whole thing.
//
// Pure functions, no DOM and no storage.
// An entry: { …fields, t: { field: when it was last changed }, by: the device that last changed its folder }

const DOC = ['folderId', 'order', 'pos', 'enabled'];
const FOLDER = ['name', 'order', 'pos', 'source'];
const KEEP_GONE = 180 * 864e5; // deleted folders are remembered this long

const canon = (v) => (v && typeof v === 'object' ? (Array.isArray(v) ? `[${v.map(canon)}]` : `{${Object.keys(v).sort().filter((k) => v[k] != null).map((k) => k + ':' + canon(v[k]))}}`) : JSON.stringify(v ?? null));
const same = (a, b, keys) => keys.every((k) => canon(a[k]) === canon(b[k]));
const pick = (o, keys) => { const r = {}; for (const k of keys) if (o[k] != null) r[k] = o[k]; return r; };
const stamps = (keys, t) => Object.fromEntries(keys.map((k) => [k, t]));
const newest = (r) => Math.max(0, ...Object.values(r?.t || {}));
const owner = (keys) => (keys === DOC ? 'folderId' : 'name'); // the field `by` goes with

// two versions of one entry: for each field, the later change (at a tie, the same one on every device)
function merge(a, b, keys) {
  if (!a || !b) return a || b;
  const r = { t: {} };
  for (const k of keys) {
    const ta = a.t[k] || 0, tb = b.t[k] || 0;
    const w = ta !== tb ? (ta > tb ? a : b) : canon(a[k]) >= canon(b[k]) ? a : b;
    if (w[k] != null) r[k] = w[k];
    r.t[k] = Math.max(ta, tb);
    if (k === owner(keys)) r.by = ta !== tb ? w.by : [a.by, b.by].filter(Boolean).sort().pop();
  }
  return r;
}
// what's in the app now, next to what was known: fields that differ were changed here
function note(was, now, keys, when, me) {
  if (same(was, now, keys)) return was;
  const r = { ...pick(now, keys), t: { ...was.t }, by: was.by };
  for (const k of keys) if (canon(was[k]) !== canon(now[k])) { r.t[k] = when(was.t[k]); if (k === owner(keys)) r.by = me; }
  return r;
}

/** A state file as read (this version's, or an older one's with one time for the whole file) → { docs, folders, gone, alias }. */
export function readable(st) {
  if (!st) return null;
  const at = Number(st.at) || 0;
  const entry = (o, keys) => ({ ...pick(o, keys), t: o.t && typeof o.t === 'object' ? { ...o.t } : stamps(keys, at), by: o.by ?? st.device });
  const docs = {}, folders = {};
  for (const [p, m] of Object.entries(st.docs || {})) if (m) docs[p] = entry(m, DOC);
  for (const f of st.folders || []) if (f?.id) folders[f.id] = entry(f, FOLDER);
  return { docs, folders, gone: { ...(st.gone || {}) }, alias: { ...(st.alias || {}) } };
}

/**
 * mine:   what this device last knew ({ docs, folders, gone, alias }), or null the first time
 * theirs: the shared file (readable()), or null when there isn't one
 * live:   { docs: { path: {folderId, order, …} }, folders: [{ id, name, … }] } as they are in the app right now
 * has:    (path) => whether the shared folder still has that document (others are forgotten)
 * → { state, changed, docs, folders }: what to remember and share; whether the shared file needs saving; and what's
 *   different for the app: docs { path: record }, folders (the whole list) or null
 */
export function reconcile({ mine, theirs, live, me, now = Date.now(), has = () => true }) {
  const first = !mine;
  const base = mine || { docs: {}, folders: {}, gone: {}, alias: {} };
  const docs = {}, folders = {}, gone = { ...base.gone }, alias = { ...base.alias, ...(theirs?.alias || {}) };
  const after = (t) => Math.max(now, (t || 0) + 1); // (never earlier than the change it follows, whatever this device's clock says)
  const start = theirs ? 0 : now; // joining a library that's already shared, its order counts; starting one, this device's does

  // 1. what was changed here since last time
  for (const f of live.folders) {
    const was = base.folders[f.id];
    if (was) folders[f.id] = note(was, f, FOLDER, after, me);
    else if (theirs?.folders[f.id] && !gone[f.id]) folders[f.id] = { ...pick(f, FOLDER), t: stamps(FOLDER, 0), by: me }; // (heard of from there)
    else { folders[f.id] = { ...pick(f, FOLDER), t: stamps(FOLDER, first ? start : after(gone[f.id])), by: me }; delete gone[f.id]; }
  }
  const liveIds = new Set(live.folders.map((f) => f.id));
  for (const id in base.folders) if (!liveIds.has(id)) gone[id] = after(newest(base.folders[id]));
  for (const [p, d] of Object.entries(live.docs)) {
    const was = base.docs[p];
    if (was) docs[p] = note(was, d, DOC, after, me);
    else docs[p] = { ...pick(d, DOC), t: stamps(DOC, first ? start : theirs?.docs[p] ? 0 : after(0)), by: me }; // (new to this device: its place there counts)
  }

  // 2. together with the shared file, piece by piece
  for (const p in base.docs) if (!docs[p]) docs[p] = base.docs[p]; // (not on this device yet)
  if (theirs) {
    for (const p in theirs.docs) docs[p] = merge(docs[p], theirs.docs[p], DOC);
    for (const id in theirs.gone) gone[id] = Math.max(gone[id] || 0, theirs.gone[id]);
    const joining = [];
    for (const id in theirs.folders) {
      // a folder of the same name made separately here and there is one folder: the shared one's
      if (!folders[id] && !(gone[id] >= newest(theirs.folders[id]))) {
        for (const x in folders) if (!theirs.folders[x] && !alias[x] && folders[x].name === theirs.folders[id].name) joining.push([x, id]);
      }
      folders[id] = merge(folders[id], theirs.folders[id], FOLDER);
    }
    for (const [x, id] of joining) alias[x] = id;
  }
  for (const id in alias) if (folders[id]) gone[id] = Math.max(gone[id] || 0, newest(folders[id]));
  for (const id in gone) {
    if (folders[id] && gone[id] >= newest(folders[id])) delete folders[id];
    else if (folders[id]) delete gone[id]; // brought back since
    if (now - gone[id] > KEEP_GONE) delete gone[id];
  }
  const real = (id) => { for (let i = 0; id && alias[id] && i < 9; i++) id = alias[id]; return id; };
  for (const p in docs) {
    if (!has(p) && !live.docs[p]) { delete docs[p]; continue; }
    const to = real(docs[p].folderId);
    if (to !== docs[p].folderId) docs[p] = { ...docs[p], folderId: to };
  }

  // 3. what that means for the app, and for the file
  const outDocs = {};
  for (const p in live.docs) {
    const d = docs[p];
    const rec = { folderId: d.folderId && folders[d.folderId] ? d.folderId : null, order: d.order, pos: d.pos, enabled: d.enabled };
    if (!same(rec, live.docs[p], DOC)) outDocs[p] = rec;
  }
  const list = Object.entries(folders).map(([id, f]) => ({ id, ...f }));
  const foldersDiffer = list.length !== live.folders.length || live.folders.some((f) => !folders[f.id] || !same(folders[f.id], f, FOLDER));
  const state = { docs, folders, gone, alias };
  const plain = (s) => canon({ d: s.docs, f: s.folders, g: s.gone, a: s.alias });
  return { state, changed: !theirs || plain(state) !== plain(theirs), docs: outDocs, folders: foldersDiffer ? list : null };
}

/** The shared file's contents. (Older versions of the app read docs, folders and at.) */
export function toFile(state, me, now = Date.now()) {
  return { v: 2, at: now, device: me, folders: Object.entries(state.folders).map(([id, f]) => ({ id, ...f })), gone: state.gone, alias: state.alias, docs: Object.fromEntries(Object.entries(state.docs).map(([p, d]) => [p, { ...d, folderId: d.folderId || null }])) };
}
