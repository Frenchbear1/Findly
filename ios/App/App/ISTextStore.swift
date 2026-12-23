import Foundation
import SQLite3

/// The library's page text, in a database on the iPhone instead of in the app's memory. Everything that reads or
/// writes it goes through here: the page (ISIndexPlugin) and iCloud sync (ISCloudSync).
///
/// Searching has two steps. Each page has a 1 KB fingerprint (one bit for every run of three letters or digits on
/// it, worked out exactly as in search.js): a page missing a run the search needs can't match, and is never read.
/// The rest are matched exactly, several at a time on the phone's cores, with the rules the app uses everywhere.
/// (It replaces a full-text index that was three times the size of the text itself, and took most of the time of
/// bringing a document in.) Nothing ever needs all the text in memory, however big the library gets.
final class ISTextStore: @unchecked Sendable {
    static let shared = ISTextStore()

    private let writeLock = NSRecursiveLock()
    private var w: OpaquePointer? // the one connection that writes
    private let poolLock = NSLock()
    private var pool: [OpaquePointer] = [] // connections for reading (WAL: they work while something's being written)
    private var opened = false
    private let TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private lazy var dbURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("findly-text.sqlite")
    }()

    // MARK: opening

    private func err(_ db: OpaquePointer?) -> NSError {
        NSError(domain: "ISTextStore", code: 1, userInfo: [NSLocalizedDescriptionKey: db.map { String(cString: sqlite3_errmsg($0)) } ?? "can't open the text database"])
    }
    @discardableResult private func exec(_ db: OpaquePointer?, _ sql: String) -> Bool { sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK }
    private func prepare(_ db: OpaquePointer?, _ sql: String) -> OpaquePointer? {
        var st: OpaquePointer?
        return sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK ? st : nil
    }
    private func number(_ db: OpaquePointer?, _ sql: String) -> Int {
        guard let st = prepare(db, sql) else { return 0 }
        defer { sqlite3_finalize(st) }
        return sqlite3_step(st) == SQLITE_ROW ? Int(sqlite3_column_int64(st, 0)) : 0
    }
    // (with its length, so a page with a stray zero character in it isn't cut short)
    private func text(_ st: OpaquePointer?, _ col: Int32) -> String {
        guard let c = sqlite3_column_text(st, col) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: c, count: Int(sqlite3_column_bytes(st, col))), as: UTF8.self)
    }
    private func bind(_ st: OpaquePointer?, _ col: Int32, _ s: String) {
        var s = s
        s.withUTF8 { p in
            _ = p.withMemoryRebound(to: CChar.self) { sqlite3_bind_text(st, col, $0.baseAddress ?? UnsafePointer(bitPattern: 1), Int32($0.count), TRANSIENT) }
        }
    }

    func open() throws {
        writeLock.lock(); defer { writeLock.unlock() }
        if opened { return }
        guard sqlite3_open_v2(dbURL.path, &w, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let e = err(w); sqlite3_close(w); w = nil; throw e
        }
        sqlite3_busy_timeout(w, 15000)
        exec(w, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;")
        exec(w, "CREATE TABLE IF NOT EXISTS pages(id INTEGER PRIMARY KEY, doc TEXT NOT NULL, n INTEGER NOT NULL, text TEXT NOT NULL);")
        exec(w, "CREATE UNIQUE INDEX IF NOT EXISTS pages_doc ON pages(doc, n);")
        exec(w, "CREATE TABLE IF NOT EXISTS sig(id INTEGER PRIMARY KEY, bits BLOB NOT NULL);")
        // each document's page lengths and first words, so opening the app doesn't read every page to count them
        exec(w, "CREATE TABLE IF NOT EXISTS docinfo(doc TEXT PRIMARY KEY, lens BLOB NOT NULL, opening TEXT NOT NULL) WITHOUT ROWID;")
        if number(w, "PRAGMA user_version") < 2 { exec(w, "DROP TABLE IF EXISTS fts; PRAGMA user_version=2;") } // the old index
        // rebuilt from the documents if ever lost: not part of the phone's backup
        for ext in ["", "-wal", "-shm"] {
            var u = URL(fileURLWithPath: dbURL.path + ext)
            var v = URLResourceValues(); v.isExcludedFromBackup = true
            try? u.setResourceValues(v)
        }
        opened = true
        DispatchQueue.global(qos: .utility).async { self.upgrade() }
    }

    private func reader() throws -> OpaquePointer {
        try open()
        poolLock.lock()
        if let r = pool.popLast() { poolLock.unlock(); return r }
        poolLock.unlock()
        var r: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &r, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db = r else {
            let e = err(r); sqlite3_close(r); throw e
        }
        sqlite3_busy_timeout(db, 5000)
        exec(db, "PRAGMA cache_size=-2000;") // about 2 MB each
        return db
    }
    private func giveBack(_ r: OpaquePointer) {
        poolLock.lock(); defer { poolLock.unlock() }
        if pool.count < 5 { pool.append(r) } else { sqlite3_close(r) }
    }

    // MARK: fingerprints (search.js: addSig — the two must agree bit for bit)

    static let sigBytes = 1024
    private static let code: [Int32] = {
        var t = [Int32](repeating: -1, count: 256)
        for i in 0..<26 { t[65 + i] = Int32(i); t[97 + i] = Int32(i) }
        for i in 0..<10 { t[48 + i] = Int32(26 + i) }
        return t
    }()
    static func sig(_ s: String) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: sigBytes)
        var s = s
        s.withUTF8 { p in
            code.withUnsafeBufferPointer { t in
                var a: Int32 = -1, b: Int32 = -1
                var i = 0
                while i < p.count {
                    var c = t[Int(p[i])]
                    // the long s and the Kelvin sign match s and k
                    if p[i] == 0xC5 && i + 1 < p.count && p[i + 1] == 0xBF { c = 18; i += 1 }
                    else if p[i] == 0xE2 && i + 2 < p.count && p[i + 1] == 0x84 && p[i + 2] == 0xAA { c = 10; i += 2 }
                    if a >= 0 && b >= 0 && c >= 0 {
                        let h = Int((UInt32(bitPattern: a * 1296 + b * 36 + c) &* 0x9E37_79B1) >> 19)
                        out[h >> 3] |= 1 << UInt8(h & 7)
                    }
                    a = b; b = c
                    i += 1
                }
            }
        }
        return out
    }

    // MARK: the library

    private var generation = 0 // goes up with every change (under writeLock)

    /// Adds a document's pages: from page `start` on, or (nil) in place of whatever was stored. → pages it has now.
    @discardableResult func put(_ doc: String, _ pages: [String], start: Int?) throws -> Int {
        try open()
        writeLock.lock(); defer { writeLock.unlock() }
        guard exec(w, "BEGIN IMMEDIATE") else { throw err(w) }
        if start == nil { removeRows(doc) }
        let from = start ?? 0
        let ins = prepare(w, "INSERT OR REPLACE INTO pages(doc, n, text) VALUES(?, ?, ?)")
        let sins = prepare(w, "INSERT OR REPLACE INTO sig(id, bits) VALUES(?, ?)")
        defer { sqlite3_finalize(ins); sqlite3_finalize(sins) }
        var ok = ins != nil && sins != nil
        var lens = from > 0 ? lensOf(doc) ?? [] : []
        var opening = from > 0 ? openingOf(doc) : ""
        while lens.count > from { lens.removeLast() }
        for (i, t) in pages.enumerated() where ok {
            bind(ins, 1, doc)
            sqlite3_bind_int(ins, 2, Int32(from + i))
            bind(ins, 3, t)
            ok = sqlite3_step(ins) == SQLITE_DONE
            sqlite3_reset(ins)
            guard ok else { break }
            sqlite3_bind_int64(sins, 1, sqlite3_last_insert_rowid(w))
            Self.sig(t).withUnsafeBytes { _ = sqlite3_bind_blob(sins, 2, $0.baseAddress, Int32($0.count), TRANSIENT) }
            ok = sqlite3_step(sins) == SQLITE_DONE
            sqlite3_reset(sins)
            lens.append(Int32(t.utf16.count))
            if opening.isEmpty && from + i < 4 { opening = Self.start(of: t) }
        }
        if ok { ok = saveInfo(doc, lens, opening) }
        if ok && exec(w, "COMMIT") { generation += 1; return lens.count }
        let e = err(w)
        exec(w, "ROLLBACK")
        throw e
    }

    private static func start(of t: String) -> String { t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : String(t.prefix(1200)) }
    private func lensOf(_ doc: String) -> [Int32]? {
        guard let st = prepare(w, "SELECT lens FROM docinfo WHERE doc = ?") else { return nil }
        defer { sqlite3_finalize(st) }
        bind(st, 1, doc)
        return sqlite3_step(st) == SQLITE_ROW ? ints(st, 0) : nil
    }
    private func openingOf(_ doc: String) -> String {
        guard let st = prepare(w, "SELECT opening FROM docinfo WHERE doc = ?") else { return "" }
        defer { sqlite3_finalize(st) }
        bind(st, 1, doc)
        return sqlite3_step(st) == SQLITE_ROW ? text(st, 0) : ""
    }
    private func ints(_ st: OpaquePointer?, _ col: Int32) -> [Int32] {
        let n = Int(sqlite3_column_bytes(st, col)) / 4
        guard n > 0, let p = sqlite3_column_blob(st, col) else { return [] }
        return [Int32](unsafeUninitializedCapacity: n) { b, c in memcpy(b.baseAddress!, p, n * 4); c = n }
    }
    private func saveInfo(_ doc: String, _ lens: [Int32], _ opening: String) -> Bool {
        guard let st = prepare(w, "INSERT OR REPLACE INTO docinfo(doc, lens, opening) VALUES(?, ?, ?)") else { return false }
        defer { sqlite3_finalize(st) }
        bind(st, 1, doc)
        lens.withUnsafeBytes { _ = sqlite3_bind_blob(st, 2, $0.baseAddress ?? UnsafeRawPointer(bitPattern: 1), Int32($0.count), TRANSIENT) }
        bind(st, 3, opening)
        return sqlite3_step(st) == SQLITE_DONE
    }

    private func removeRows(_ doc: String) {
        for sql in ["DELETE FROM sig WHERE id IN (SELECT id FROM pages WHERE doc = ?)", "DELETE FROM pages WHERE doc = ?", "DELETE FROM docinfo WHERE doc = ?"] {
            guard let st = prepare(w, sql) else { continue }
            bind(st, 1, doc)
            sqlite3_step(st)
            sqlite3_finalize(st)
        }
    }
    func remove(_ docs: [String]) throws {
        try open()
        writeLock.lock(); defer { writeLock.unlock() }
        guard exec(w, "BEGIN IMMEDIATE") else { throw err(w) }
        for d in docs { removeRows(d) }
        guard exec(w, "COMMIT") else { let e = err(w); exec(w, "ROLLBACK"); throw e }
        generation += 1
    }
    func clear() throws {
        try open()
        writeLock.lock(); defer { writeLock.unlock() }
        guard exec(w, "BEGIN IMMEDIATE; DELETE FROM pages; DELETE FROM sig; DELETE FROM docinfo; COMMIT") else { let e = err(w); exec(w, "ROLLBACK"); throw e }
        generation += 1
    }

    /// Characters on each page of every document (as the page counts them: UTF-16).
    func lens() throws -> [String: [Int]] {
        let r = try reader(); defer { giveBack(r) }
        var out: [String: [Int]] = [:]
        if let st = prepare(r, "SELECT doc, lens FROM docinfo") {
            while sqlite3_step(st) == SQLITE_ROW { out[text(st, 0)] = ints(st, 1).map(Int.init) }
            sqlite3_finalize(st)
        }
        // (documents stored by an older version, until upgrade() has been through them)
        for d in try index().docs.keys where out[d] == nil {
            guard let st = prepare(r, "SELECT length(text) FROM pages WHERE doc = ? ORDER BY n") else { continue }
            bind(st, 1, d)
            var l: [Int] = []
            while sqlite3_step(st) == SQLITE_ROW { l.append(Int(sqlite3_column_int(st, 0))) }
            sqlite3_finalize(st)
            out[d] = l
        }
        return out
    }
    func openings() throws -> [String: String] {
        let r = try reader(); defer { giveBack(r) }
        var out: [String: String] = [:]
        if let st = prepare(r, "SELECT doc, opening FROM docinfo WHERE opening <> ''") {
            while sqlite3_step(st) == SQLITE_ROW { out[text(st, 0)] = text(st, 1) }
            sqlite3_finalize(st)
        }
        return out
    }
    /// Pages from..<to of a document, one at a time; `fn` returns false to stop.
    func eachPage(_ doc: String, from: Int = 0, to: Int = Int(Int32.max), _ fn: (String) -> Bool) throws {
        let r = try reader(); defer { giveBack(r) }
        guard let st = prepare(r, "SELECT text FROM pages WHERE doc = ? AND n >= ? AND n < ? ORDER BY n") else { throw err(r) }
        defer { sqlite3_finalize(st) }
        bind(st, 1, doc)
        sqlite3_bind_int(st, 2, Int32(clamping: max(0, from)))
        sqlite3_bind_int(st, 3, Int32(clamping: to))
        while sqlite3_step(st) == SQLITE_ROW { if !autoreleasepool(invoking: { fn(self.text(st, 0)) }) { return } }
    }

    /// Documents stored before fingerprints existed get theirs, a few hundred pages at a time in the background
    /// (until then their pages are simply all read when searching).
    private func upgrade() {
        guard let docs = try? index().docs.keys else { return }
        var did = false
        for d in docs {
            writeLock.lock()
            let have = lensOf(d) != nil
            writeLock.unlock()
            if have { continue }
            did = true
            var lens: [Int32] = [], opening = "", n = 0
            while true {
                writeLock.lock()
                exec(w, "BEGIN IMMEDIATE")
                var got = 0
                if let st = prepare(w, "SELECT id, text FROM pages WHERE doc = ? AND n >= ? ORDER BY n LIMIT 300"),
                   let sins = prepare(w, "INSERT OR REPLACE INTO sig(id, bits) VALUES(?, ?)") {
                    bind(st, 1, d)
                    sqlite3_bind_int(st, 2, Int32(n))
                    while sqlite3_step(st) == SQLITE_ROW {
                        let t = text(st, 1)
                        sqlite3_bind_int64(sins, 1, sqlite3_column_int64(st, 0))
                        Self.sig(t).withUnsafeBytes { _ = sqlite3_bind_blob(sins, 2, $0.baseAddress, Int32($0.count), TRANSIENT) }
                        sqlite3_step(sins)
                        sqlite3_reset(sins)
                        lens.append(Int32(t.utf16.count))
                        if opening.isEmpty && n + got < 4 { opening = Self.start(of: t) }
                        got += 1
                    }
                    sqlite3_finalize(st)
                    sqlite3_finalize(sins)
                }
                n += got
                // (replaced or removed meanwhile: put() has written its own by now)
                if got == 0 && n > 0 && lensOf(d) == nil { _ = saveInfo(d, lens, opening) }
                exec(w, "COMMIT")
                writeLock.unlock()
                if got == 0 { break }
            }
        }
        // give back the space the old index took
        writeLock.lock(); defer { writeLock.unlock() }
        if did || number(w, "PRAGMA freelist_count") > 4096 {
            if number(w, "PRAGMA freelist_count") * 3 > number(w, "PRAGMA page_count") {
                exec(w, "VACUUM")
                generation += 1
                exec(w, "PRAGMA wal_checkpoint(TRUNCATE)")
            }
        }
    }

    // MARK: which pages there are

    struct Index { var docs: [String: Range<Int>] = [:]; var ids: [Int64] = []; var ns: [Int32] = [] }
    private var cached: (gen: Int, index: Index)?
    private let indexLock = NSLock()
    /// Every page's row and number, by document (from the database's own index: no text is read).
    private func index() throws -> Index {
        try open()
        writeLock.lock(); let gen = generation; writeLock.unlock()
        indexLock.lock(); defer { indexLock.unlock() }
        if let c = cached, c.gen == gen { return c.index }
        let r = try reader(); defer { giveBack(r) }
        var x = Index()
        guard let st = prepare(r, "SELECT doc, n, id FROM pages INDEXED BY pages_doc ORDER BY doc, n") else { throw err(r) }
        defer { sqlite3_finalize(st) }
        var last = "", from = 0
        var lastBytes: [UInt8] = []
        while sqlite3_step(st) == SQLITE_ROW {
            guard let p = sqlite3_column_text(st, 0) else { continue }
            let c = Int(sqlite3_column_bytes(st, 0))
            if c != lastBytes.count || (c > 0 && memcmp(p, lastBytes, c) != 0) {
                if !x.ids.isEmpty { x.docs[last] = from..<x.ids.count }
                from = x.ids.count
                last = text(st, 0)
                lastBytes = Array(UnsafeBufferPointer(start: p, count: c))
            }
            x.ns.append(sqlite3_column_int(st, 1))
            x.ids.append(sqlite3_column_int64(st, 2))
        }
        if !x.ids.isEmpty { x.docs[last] = from..<x.ids.count }
        cached = (gen, x)
        return x
    }

    // MARK: searching

    indirect enum Node { case term(Int), and([Node]), or([Node]), not(Node) }
    struct Term {
        var neg: Bool, color: Int32
        var bits: [Int] // what a page's fingerprint must have
        var lit: [UInt16]? // the words, matched directly (see literal)…
        var re: NSRegularExpression? // …or, with accented letters in any case, the pattern
    }
    struct Query {
        var mode: String, dist: Int, matchCase: Bool, whole: Bool
        var ast: Node?
        var terms: [Term]
        var everyPosition = false // (otherwise a search with a huge number of hits only counts them, page by page)
    }
    /// One document's hits: its pages, how many on each, and (start, end, colour) for every hit — nil when there are
    /// too many to be worth sending: the page works them out for the pages it shows.
    struct Found { var doc: String; var ns: [Int32]; var counts: [Int32]; var data: [Int32]?; var hits: Int }

    private static let maxPositions = 150_000
    private final class Shared: @unchecked Sendable {
        let lock = NSLock()
        var next = 0, total = 0, stop = false
        var error: Error?
        func take(_ of: Int) -> Int? { lock.lock(); defer { lock.unlock() }; if stop || next >= of { return nil }; next += 1; return next - 1 }
        func add(_ n: Int) -> Int { lock.lock(); defer { lock.unlock() }; total += n; return total }
        func end(_ e: Error?) { lock.lock(); stop = true; if let e = e { error = e }; lock.unlock() }
        var ended: Bool { lock.lock(); defer { lock.unlock() }; return stop }
    }
    private struct Part { var ns: [Int32] = [], counts: [Int32] = [], data: [Int32]? = [], at: [Int32] = [], hits = 0 }

    /// nil if `current` said to stop.
    func search(_ q: Query, _ ids: [String], current: @escaping () -> Bool) throws -> [Found]? {
        let x = try index()
        // 1. the pages that can match, in the order asked
        var ruledOut: Set<Int64>? = nil
        if let ok = sieve(q) {
            let r = try reader(); defer { giveBack(r) }
            guard let st = prepare(r, "SELECT id, bits FROM sig") else { throw err(r) }
            defer { sqlite3_finalize(st) }
            var no = Set<Int64>(), k = 0
            // (the ones ruled out, so a page with no fingerprint yet is still read)
            while sqlite3_step(st) == SQLITE_ROW {
                k += 1
                if k & 1023 == 0 && !current() { return nil }
                guard sqlite3_column_bytes(st, 1) == Int32(Self.sigBytes), let p = sqlite3_column_blob(st, 1) else { continue }
                if !ok(p.assumingMemoryBound(to: UInt8.self)) { no.insert(sqlite3_column_int64(st, 0)) }
            }
            ruledOut = no
        }
        if !current() { return nil }
        var rows: [(id: Int64, n: Int32, doc: Int32)] = []
        for (k, d) in ids.enumerated() {
            guard let range = x.docs[d] else { continue }
            for i in range where !(ruledOut?.contains(x.ids[i]) ?? false) { rows.append((x.ids[i], x.ns[i], Int32(k))) }
        }
        // 2. match those exactly, a slice at a time on a few cores
        let step = 64
        let slices = (rows.count + step - 1) / step
        var parts = [Part](repeating: Part(), count: slices)
        let shared = Shared()
        let workers = max(1, min(4, min(slices, ProcessInfo.processInfo.activeProcessorCount)))
        parts.withUnsafeMutableBufferPointer { out in
            let out = UnsafeMutableBufferPointer(rebasing: out[...])
            let list = rows
            DispatchQueue.concurrentPerform(iterations: slices == 0 ? 0 : workers) { _ in
                guard let r = try? self.reader() else { return shared.end(NSError(domain: "ISTextStore", code: 2)) }
                defer { self.giveBack(r) }
                guard let st = self.prepare(r, "SELECT text FROM pages WHERE id = ?") else { return shared.end(self.err(r)) }
                defer { sqlite3_finalize(st) }
                let m = Matcher(q)
                while let s = shared.take(slices) {
                    if !current() { return shared.end(nil) }
                    var part = Part()
                    if !q.everyPosition && shared.add(0) > Self.maxPositions { part.data = nil }
                    autoreleasepool {
                        for row in list[(s * step)..<min(list.count, (s + 1) * step)] {
                            sqlite3_bind_int64(st, 1, row.id)
                            if sqlite3_step(st) == SQLITE_ROW, let p = sqlite3_column_text16(st, 0) {
                                let n = Int(sqlite3_column_bytes16(st, 0)) / 2
                                let c = m.match(p.assumingMemoryBound(to: UInt16.self), n, &part.data)
                                if c >= 0 { part.ns.append(row.n); part.counts.append(Int32(c)); part.at.append(row.doc); part.hits += c }
                            }
                            sqlite3_reset(st)
                        }
                    }
                    if shared.add(part.hits) > Self.maxPositions && !q.everyPosition { part.data = nil }
                    out[s] = part
                }
            }
        }
        if let e = shared.error { throw e }
        if shared.ended || !current() { return nil }
        // 3. by document again
        var found: [Found] = []
        var last: Int32 = -1
        for p in parts {
            var at = 0
            for i in p.ns.indices {
                if p.at[i] != last { last = p.at[i]; found.append(Found(doc: ids[Int(last)], ns: [], counts: [], data: [], hits: 0)) }
                let c = Int(p.counts[i]), f = found.count - 1
                found[f].ns.append(p.ns[i])
                found[f].counts.append(p.counts[i])
                found[f].hits += c
                if let d = p.data { found[f].data?.append(contentsOf: d[(at * 3)..<((at + c) * 3)]) } else { found[f].data = nil }
                at += c
            }
        }
        return found
    }

    /// Whether a page with these fingerprint bits could match; nil when the search can't be narrowed.
    private func sieve(_ q: Query) -> ((UnsafePointer<UInt8>) -> Bool)? {
        let T = q.terms.map { $0.bits }
        func has(_ i: Int, _ s: UnsafePointer<UInt8>) -> Bool { for h in T[i] where s[h >> 3] & (1 << UInt8(h & 7)) == 0 { return false }; return true }
        if q.mode == "boolean" {
            guard let ast = q.ast else { return nil }
            func can(_ n: Node) -> Bool {
                switch n {
                case .term(let i): return i < T.count && !T[i].isEmpty
                case .and(let k): return k.contains(where: can)
                case .or(let k): return k.allSatisfy(can)
                case .not: return false
                }
            }
            func ok(_ n: Node, _ s: UnsafePointer<UInt8>) -> Bool {
                switch n {
                case .term(let i): return i >= T.count || has(i, s)
                case .and(let k): return k.allSatisfy { ok($0, s) }
                case .or(let k): return k.contains { ok($0, s) }
                case .not: return true
                }
            }
            return can(ast) ? { ok(ast, $0) } : nil
        }
        let pos = q.terms.indices.filter { !q.terms[$0].neg }
        if q.mode == "any" || q.mode == "phrase" { return pos.allSatisfy({ !T[$0].isEmpty }) ? { s in pos.contains { has($0, s) } } : nil }
        let need = pos.filter { !T[$0].isEmpty }
        return need.isEmpty ? nil : { s in need.allSatisfy { has($0, s) } }
    }

    // MARK: matching a page, exactly as search.js does

    // stand-ins inside a literal for "any of these characters"
    private static let SPACE: UInt16 = 1, QUOTE: UInt16 = 2, DQUOTE: UInt16 = 3, DASH: UInt16 = 4, STAR: UInt16 = 5
    /// Words (each split at its * wildcards) as something to compare characters with; nil when it takes the pattern:
    /// letters outside a–z that have an upper and a lower case.
    static func literal(_ words: [[String]], matchCase: Bool) -> [UInt16]? {
        var out: [UInt16] = []
        for (i, w) in words.enumerated() {
            if i > 0 { out.append(SPACE) }
            for (k, part) in w.enumerated() {
            if k > 0 { out.append(STAR) }
            for u in part.unicodeScalars {
                switch u {
                case "'", "’", "‘": out.append(QUOTE)
                case "\"", "“", "”": out.append(DQUOTE)
                case "-", "‐", "‑", "‒", "–", "—", "−": out.append(DASH)
                default:
                    if u.value < 128 { out.append(matchCase ? UInt16(u.value) : fold(UInt16(u.value))) }
                    else if matchCase || (String(u).lowercased() == String(u).uppercased()) { out.append(contentsOf: String(u).utf16) }
                    else { return nil }
                }
            }
            }
        }
        return out.isEmpty ? nil : out
    }
    @inline(__always) private static func fold(_ u: UInt16) -> UInt16 { u >= 65 && u <= 90 ? u + 32 : u }

    /// Letters, digits and _ (in any script), as \p{L}\p{N}_ has them.
    private static let word: [Bool] = {
        var t = [Bool](repeating: false, count: 65536)
        for i in 0..<65536 { if let s = Unicode.Scalar(UInt32(i)) { t[i] = isWord(s) } }
        return t
    }()
    private static func isWord(_ s: Unicode.Scalar) -> Bool {
        if s == "_" { return true }
        switch s.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber, .letterNumber, .otherNumber: return true
        default: return false
        }
    }

    private final class Matcher {
        let q: Query, pos: [Int], neg: [Int], word: [Bool]
        var hits: [[(Int32, Int32)]], done: [Bool]
        var ranges: [(Int32, Int32, Int32)] = []
        let lone: Bool
        init(_ q: Query) {
            self.q = q
            pos = q.terms.indices.filter { !q.terms[$0].neg }
            neg = q.terms.indices.filter { q.terms[$0].neg }
            word = ISTextStore.word
            hits = Array(repeating: [], count: q.terms.count)
            done = Array(repeating: false, count: q.terms.count)
            lone = q.mode != "boolean" && q.mode != "near" && pos.count == 1 && neg.isEmpty
        }

        private func isWordAt(_ s: UnsafePointer<UInt16>, _ n: Int, _ i: Int) -> Bool {
            let u = s[i]
            if u & 0xF800 != 0xD800 { return word[Int(u)] }
            let hi: UInt16, lo: UInt16
            if u < 0xDC00 { guard i + 1 < n else { return false }; hi = u; lo = s[i + 1] } else { guard i > 0 else { return false }; hi = s[i - 1]; lo = u }
            guard hi & 0xFC00 == 0xD800, lo & 0xFC00 == 0xDC00 else { return false }
            return Unicode.Scalar(0x10000 + ((UInt32(hi) & 0x3FF) << 10) + (UInt32(lo) & 0x3FF)).map(ISTextStore.isWord) ?? false
        }
        @inline(__always) private func space(_ u: UInt16) -> Bool {
            u == 32 || (u >= 9 && u <= 13) || u == 0xA0 || (u > 0x167F && (u == 0x1680 || (u >= 0x2000 && u <= 0x200A) || u == 0x2028 || u == 0x2029 || u == 0x202F || u == 0x205F || u == 0x3000 || u == 0xFEFF))
        }
        @inline(__always) private func same(_ p: UInt16, _ u: UInt16) -> Bool {
            if p > 5 {
                if q.matchCase { return p == u }
                return ISTextStore.fold(u) == p
            }
            if p == ISTextStore.QUOTE { return u == 39 || u == 0x2019 || u == 0x2018 }
            if p == ISTextStore.DQUOTE { return u == 34 || u == 0x201C || u == 0x201D }
            return u == 45 || (u >= 0x2010 && u <= 0x2014) || u == 0x2212
        }

        /// Where the rest of a literal (from its k-th part on) ends if it's at j; -1 if it isn't there. A wildcard takes
        /// as many letters as it can, as in the pattern.
        private func end(_ p: UnsafeBufferPointer<UInt16>, _ from: Int, _ s: UnsafePointer<UInt16>, _ n: Int, _ at: Int) -> Int {
            var k = from, j = at
            while k < p.count {
                if p[k] == ISTextStore.STAR {
                    var e = j
                    while e < n && isWordAt(s, n, e) { e += 1 }
                    while e >= j { let r = end(p, k + 1, s, n, e); if r >= 0 { return r }; e -= 1 }
                    return -1
                }
                if p[k] == ISTextStore.SPACE {
                    let a = j
                    while j < n && space(s[j]) { j += 1 }
                    if j == a { return -1 }
                } else {
                    if j >= n || !same(p[k], s[j]) { return -1 }
                    j += 1
                }
                k += 1
            }
            return q.whole && j < n && isWordAt(s, n, j) ? -1 : j
        }

        /// Every place a term is found, up to 4,000 on a page (as search.js).
        private func find(_ i: Int, _ s: UnsafePointer<UInt16>, _ n: Int, _ hit: (Int32, Int32) -> Void) {
            let t = q.terms[i]
            var found = 0
            if let lit = t.lit {
                let first = lit[0]
                lit.withUnsafeBufferPointer { p in
                    var at = 0
                    while at < n {
                        if first != ISTextStore.STAR && !same(first, s[at]) { at += 1; continue }
                        if q.whole && at > 0 && isWordAt(s, n, at - 1) { at += 1; continue }
                        let j = end(p, 0, s, n, at)
                        if j <= at { at += 1; continue }
                        hit(Int32(at), Int32(j))
                        found += 1
                        if found >= 4000 { return }
                        at = j
                    }
                }
            } else if let re = t.re {
                let str = NSString(characters: s, length: n) as String
                for m in re.matches(in: str, options: [], range: NSRange(location: 0, length: n)) where m.range.length > 0 {
                    hit(Int32(m.range.location), Int32(m.range.location + m.range.length))
                    found += 1
                    if found >= 4000 { return }
                }
            }
        }

        /// The page's hits, added to `out` if it's wanted. → how many, or -1 when the page isn't a match.
        func match(_ s: UnsafePointer<UInt16>, _ n: Int, _ out: inout [Int32]?) -> Int {
            if n == 0 { return -1 }
            if lone {
                var c = 0
                let color = q.terms[pos[0]].color
                if out == nil { find(pos[0], s, n) { _, _ in c += 1 } }
                else { find(pos[0], s, n) { a, b in c += 1; out!.append(a); out!.append(b); out!.append(color) } }
                return c > 0 ? c : -1
            }
            for i in done.indices { done[i] = false }
            func get(_ i: Int) -> [(Int32, Int32)] {
                if !done[i] {
                    hits[i].removeAll(keepingCapacity: true)
                    find(i, s, n) { a, b in hits[i].append((a, b)) }
                    done[i] = true
                }
                return hits[i]
            }
            if q.mode == "boolean" {
                guard let ast = q.ast else { return -1 }
                func eval(_ n: Node) -> Bool {
                    switch n {
                    case .term(let i): return i < q.terms.count && !get(i).isEmpty
                    case .and(let k): return k.allSatisfy(eval)
                    case .or(let k): return k.contains(where: eval)
                    case .not(let k): return !eval(k)
                    }
                }
                if !eval(ast) { return -1 }
            } else {
                for i in neg where !get(i).isEmpty { return -1 }
                if q.mode == "any" || q.mode == "phrase" {
                    if !pos.contains(where: { !get($0).isEmpty }) { return -1 }
                } else {
                    for i in pos where get(i).isEmpty { return -1 }
                }
            }
            ranges.removeAll(keepingCapacity: true)
            if q.mode == "near" && pos.count > 1 {
                near(s, n, pos.map(get))
                if ranges.isEmpty { return -1 }
            } else {
                for i in pos { let c = q.terms[i].color; for r in get(i) { ranges.append((r.0, r.1, c)) } }
                if ranges.isEmpty { return q.mode == "boolean" ? 0 : -1 }
            }
            // in order; where two overlap, the first (and longest) one
            ranges.sort { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 > $1.1 }
            var c = 0
            var end: Int32 = -1
            for r in ranges where r.0 >= end {
                c += 1
                end = r.1
                if out != nil { out!.append(r.0); out!.append(r.1); out!.append(r.2) }
            }
            return c
        }

        private func near(_ s: UnsafePointer<UInt16>, _ n: Int, _ found: [[(Int32, Int32)]]) {
            var starts: [Int32] = []
            var inside = false
            var i = 0
            while i < n {
                let w = isWordAt(s, n, i)
                if w && !inside { starts.append(Int32(i)) }
                inside = w
                i += 1
            }
            func wordAt(_ off: Int32) -> Int {
                var lo = 0, hi = starts.count - 1, ans = 0
                while lo <= hi { let mid = (lo + hi) >> 1; if starts[mid] <= off { ans = mid; lo = mid + 1 } else { hi = mid - 1 } }
                return ans
            }
            func within(_ ws: [Int], _ w: Int) -> Bool {
                var lo = 0, hi = ws.count - 1
                while lo <= hi {
                    let mid = (lo + hi) >> 1, v = ws[mid]
                    if v < w - q.dist { lo = mid + 1 } else if v > w + q.dist { hi = mid - 1 } else { return true }
                }
                return false
            }
            let words = found.map { $0.map { wordAt($0.0) } }
            for (k, list) in found.enumerated() {
                for (j, r) in list.enumerated() {
                    let w = words[k][j]
                    if words.indices.allSatisfy({ $0 == k || within(words[$0], w) }) { ranges.append((r.0, r.1, q.terms[pos[k]].color)) }
                }
            }
        }
    }
}
