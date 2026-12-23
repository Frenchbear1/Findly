import Foundation
import UIKit
import BackgroundTasks

/// iCloud sync, done by the app itself rather than by the web page.
///
/// With iCloud sync on, the library simply is iCloud Drive › Findly. Every device that adds a document also leaves
/// the text it read from it next to it (.findly/index/<name>.<size>.json). A device that's new to a document doesn't read
/// the PDF at all: it takes that small text file straight into its search database here, natively, one document at
/// a time, and hands the page a short list of what's ready. Nothing big crosses into the web page, nothing is
/// copied, and none of it waits for the PDFs themselves (they come down from iCloud on their own, and a page that's
/// opened before its PDF arrives is fetched there and then).
///
/// It runs whenever iCloud reports a change while the app is open, and, with "Sync in the background" on, when iOS
/// wakes Findly in the background, so the library is usually up to date before you open it.
final class ISCloudSync: NSObject {
    static let shared = ISCloudSync()

    static let refreshTask = "com.davidlabarre.instantsearch.sync"
    static let processingTask = "com.davidlabarre.instantsearch.sync.long"
    static let cloudKey = "instantsearch.icloud"
    static let backgroundKey = "findly.backgroundSync"
    static let switchKey = "findly.cloudSwitch" // "on" / "off" while the library is being moved to match the switch
    static let kinds: Set<String> = ["pdf", "docx", "txt", "text", "md", "markdown", "html", "htm", "mht", "mhtml", "rtf"]
    static let sideDir = ".findly/index/"
    static let stateFile = ".findly/library.json"

    // (stale: a copy is on this device, but iCloud has a newer one that hasn't come down yet)
    struct Entry { var path: String; var url: URL; var size: Int; var here: Bool; var mtime: Double; var stale = false }

    private let fm = FileManager.default
    private let work = DispatchQueue(label: "findly.cloudsync", qos: .utility)
    private let lock = NSLock()

    // iCloud Drive › Findly (nil until found, or when iCloud Drive is off)
    private var _docs: URL?
    private var lookedAt: Date?
    var docsURL: URL? { lock.lock(); defer { lock.unlock() }; return _docs }

    var cloudOn: Bool { UserDefaults.standard.bool(forKey: Self.cloudKey) && docsURL != nil }
    var backgroundOn: Bool { UserDefaults.standard.object(forKey: Self.backgroundKey) as? Bool ?? true }

    /// The page is told: something in the folder changed / how far the sync has got.
    var onChange: (() -> Void)?
    var onProgress: (([String: Any]) -> Void)?
    var onSwitch: ((String, [String: Any]) -> Void)? // ("cloudSwitch", progress) / ("cloudSwitched", result)

    // MARK: finding iCloud Drive › Findly

    /// Looks up the iCloud container (this can take a moment: never on the main thread). Once it's found, that's it;
    /// if it isn't (iCloud can take a while after a restart, or be turned on later), it's looked for again after a bit.
    func findContainer() {
        lock.lock()
        if _docs != nil || (lookedAt.map { Date().timeIntervalSince($0) < 15 } ?? false) { lock.unlock(); return }
        lock.unlock()
        var found: URL?
        if let c = fm.url(forUbiquityContainerIdentifier: nil) {
            let d = c.appendingPathComponent("Documents", isDirectory: true)
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
            found = d
        }
        lock.lock(); if _docs == nil { _docs = found }; lookedAt = Date(); lock.unlock()
    }

    // MARK: what iCloud knows is in the folder (on this device or not)

    private var query: NSMetadataQuery? // main thread only
    private var watching = false // (under lock)
    private var snap: [String: Entry] = [:] // rel path -> entry
    private var gathering = true
    private var signature = 0
    private var changeTimer: Timer?

    /// Starts listening to iCloud (main thread).
    func watch() {
        guard query == nil, docsURL != nil else { return }
        let q = NSMetadataQuery()
        q.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        q.predicate = NSPredicate(format: "%K LIKE '*'", NSMetadataItemFSNameKey)
        q.notificationBatchingInterval = 2 // a big download sends thousands of updates: take them in batches
        NotificationCenter.default.addObserver(self, selector: #selector(updated), name: .NSMetadataQueryDidUpdate, object: q)
        NotificationCenter.default.addObserver(self, selector: #selector(updated), name: .NSMetadataQueryDidFinishGathering, object: q)
        query = q
        lock.lock(); watching = true; lock.unlock()
        q.start()
    }
    func unwatch() {
        query?.stop()
        if let q = query { NotificationCenter.default.removeObserver(self, name: nil, object: q) }
        query = nil
        lock.lock(); snap = [:]; gathering = true; signature = 0; watching = false; lock.unlock()
    }

    @objc private func updated() {
        guard let q = query, let root = docsURL else { return }
        q.disableUpdates()
        var out: [String: Entry] = [:]
        var sig = 0
        for i in 0..<q.resultCount {
            guard let item = q.result(at: i) as? NSMetadataItem, let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL else { continue }
            if (item.value(forAttribute: NSMetadataItemContentTypeKey) as? String) == "public.folder" { continue }
            guard let path = rel(url, root) else { continue }
            let size = (item.value(forAttribute: NSMetadataItemFSSizeKey) as? NSNumber)?.intValue ?? 0
            let status = item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String
            let here = status == NSMetadataUbiquitousItemDownloadingStatusCurrent
            let date = (item.value(forAttribute: NSMetadataItemFSContentChangeDateKey) as? Date)?.timeIntervalSince1970 ?? 0
            out[path] = Entry(path: path, url: url, size: size, here: here, mtime: date * 1000, stale: status == NSMetadataUbiquitousItemDownloadingStatusDownloaded)
            // (with its date: moving a document in the library can leave the library file exactly the same size)
            var h = Hasher(); h.combine(path); h.combine(size); h.combine(here); h.combine(Int(date))
            sig = sig &+ h.finalize()
        }
        let stillGathering = q.isGathering
        q.enableUpdates()
        lock.lock()
        let changed = sig != signature || gathering != stillGathering
        snap = out; gathering = stillGathering; signature = sig
        lock.unlock()
        // only when something the library cares about changed (a file came, went, changed size or finished
        // downloading), and not more than every few seconds
        guard changed else { return }
        changeTimer?.invalidate()
        changeTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            self?.onChange?()
            self?.kick()
        }
    }

    // files this app has just deleted or moved away: iCloud's own list still has them for a few seconds
    private var left: [String: Date] = [:] // (under lock)
    func noteGone(_ path: String) { lock.lock(); snap[path] = nil; left[path] = Date(); lock.unlock() }

    /// Everything in the folder: what iCloud reports plus what's on disk (whichever knows more).
    func entries() -> (items: [String: Entry], gathering: Bool) {
        guard let root = docsURL else { return ([:], false) }
        lock.lock()
        left = left.filter { Date().timeIntervalSince($0.value) < 60 }
        var all = snap.filter { left[$0.key] == nil }
        let g = watching && gathering
        lock.unlock()
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .isDirectoryKey]
        guard let walk = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsPackageDescendants]) else { return (all, g) }
        for case let url as URL in walk {
            let name = url.lastPathComponent
            if name == "Inbox" { walk.skipDescendants(); continue }
            if name == ".findly" { continue } // Findly's own folder: walked like the rest
            if name.hasPrefix(".") {
                if name.hasSuffix(".icloud") { // an older iOS's stand-in for a file not on this device yet
                    let real = url.deletingLastPathComponent().appendingPathComponent(String(name.dropFirst().dropLast(7)))
                    guard let path = rel(real, root), all[path] == nil else { continue }
                    all[path] = Entry(path: path, url: real, size: placeholderSize(url), here: false, mtime: 0)
                } else if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { walk.skipDescendants() }
                continue
            }
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true, let path = rel(url, root) else { continue }
            let here = v.isUbiquitousItem != true || v.ubiquitousItemDownloadingStatus == .current
            if let known = all[path], known.here || !here { continue }
            all[path] = Entry(path: path, url: url, size: v.fileSize ?? 0, here: here, mtime: (v.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000, stale: v.ubiquitousItemDownloadingStatus == .downloaded)
        }
        return (all, g)
    }

    private func placeholderSize(_ url: URL) -> Int {
        guard let d = try? Data(contentsOf: url),
              let p = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Any] else { return 0 }
        return (p["NSURLFileSizeKey"] as? NSNumber)?.intValue ?? 0
    }

    private func canon(_ url: URL) -> String {
        var p = url.resolvingSymlinksInPath().standardizedFileURL.path
        if p.hasPrefix("/private/var/") { p = String(p.dropFirst(8)) }
        return p
    }
    // (no disk access per file: the folder's own path is worked out once, and iCloud's paths only differ from it by
    // a leading /private)
    private var baseFor: (root: URL, base: String)?
    private func rel(_ url: URL, _ root: URL) -> String? {
        lock.lock()
        var base = baseFor?.root == root ? baseFor!.base : nil
        lock.unlock()
        if base == nil {
            base = canon(root) + "/"
            lock.lock(); baseFor = (root, base!); lock.unlock()
        }
        var p = url.standardizedFileURL.path
        if p.hasPrefix("/private/var/") { p = String(p.dropFirst(8)) }
        // (accented names written one way: a name typed on one device can come back from another taken apart into
        // letter and accent, and the page would take it for a different file)
        return p.hasPrefix(base!) ? String(p.dropFirst(base!.count)).precomposedStringWithCanonicalMapping : nil
    }

    /// A name safe to use for a file (same as the page's safeName()).
    static func safeName(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "\\/:*?\"<>|").union(CharacterSet(charactersIn: Unicode.Scalar(UInt8(0))...Unicode.Scalar(UInt8(0x1f))))
        var safe = String.UnicodeScalarView()
        for u in name.unicodeScalars { safe.append(bad.contains(u) ? Unicode.Scalar(UInt8(0x2d)) : u) }
        return String(safe)
    }
    /// The text file for a document (same naming as the page's sideKey()). The size is part of it: documents of the
    /// same name in different folders ("Chapter 1.pdf") each have their own, and so does each edition.
    static func sideKey(_ name: String, _ size: Int) -> String {
        var safe = safeName(name.precomposedStringWithCanonicalMapping)
        if safe.utf8.count > 200 { // (a file name can only be so long)
            var h: UInt32 = 0x811C_9DC5
            for b in safe.utf8 { h = (h ^ UInt32(b)) &* 0x0100_0193 }
            var short = String.UnicodeScalarView()
            short.append(contentsOf: safe.unicodeScalars.prefix(40))
            safe = String(short) + "~" + String(h, radix: 16)
        }
        return "\(sideDir)\(safe).\(size).json"
    }
    /// How older versions named it: by the document's name alone.
    static func oldSideKey(_ name: String) -> String { sideDir + safeName(name) + ".json" }
    private func side(_ doc: Entry, _ all: [String: Entry]) -> Entry? {
        let name = (doc.path as NSString).lastPathComponent
        return all[Self.sideKey(name, doc.size)] ?? all[Self.oldSideKey(name)]
    }
    static func isDocument(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        guard let name = parts.last, parts.first != "Inbox", parts.first != "Backups", parts.first != ".findly" else { return false }
        if parts.contains(where: { $0.hasPrefix(".") }) || name == "Put documents here.txt" { return false }
        return kinds.contains((name as NSString).pathExtension.lowercased())
    }

    // MARK: what the page already has, and what's ready for it

    private let support: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    // these small files are read and written from more than one thread (the sync runs for minutes; the page takes
    // what's ready meanwhile), so one at a time
    private let fileLock = NSLock()
    private var knownURL: URL { support.appendingPathComponent("findly-cloud-known.json") }
    private var inboxURL: URL { support.appendingPathComponent("findly-cloud-inbox.json") }
    private var idsURL: URL { support.appendingPathComponent("findly-cloud-ids.json") }
    private var rejectedURL: URL { support.appendingPathComponent("findly-cloud-rejected.json") }

    private func readJSON<T>(_ url: URL, _ fallback: T) -> T {
        guard let d = try? Data(contentsOf: url), let v = try? JSONSerialization.jsonObject(with: d) as? T else { return fallback }
        return v
    }
    private func writeJSON(_ url: URL, _ v: Any) {
        if let d = try? JSONSerialization.data(withJSONObject: v) { try? d.write(to: url, options: .atomic) }
    }

    /// The paths the page has in its library (or is reading right now): never taken in twice. `ids`: documents it
    /// knows but lost the text of (a phone set up from a backup): they come in again as the same documents.
    func setKnown(_ paths: [String], ids: [String: String] = [:]) {
        fileLock.lock(); defer { fileLock.unlock() }
        writeJSON(idsURL, ids)
        // (anything handed over but not listed yet stays known too)
        let inbox: [[String: Any]] = readJSON(inboxURL, [])
        writeJSON(knownURL, paths + inbox.compactMap { $0["path"] as? String })
    }
    /// Documents taken in and waiting for the page to add them; what's handed over counts as known from now on.
    func takeInbox(_ done: @escaping ([[String: Any]]) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            self.fileLock.lock()
            let items: [[String: Any]] = self.readJSON(self.inboxURL, [])
            if !items.isEmpty {
                var known: [String] = self.readJSON(self.knownURL, [])
                known.append(contentsOf: items.compactMap { $0["path"] as? String })
                self.writeJSON(self.knownURL, known)
                try? self.fm.removeItem(at: self.inboxURL)
            }
            self.fileLock.unlock()
            done(items)
        }
    }
    private func addToInbox(_ item: [String: Any]) {
        fileLock.lock(); defer { fileLock.unlock() }
        var inbox: [[String: Any]] = readJSON(inboxURL, [])
        inbox.append(item)
        writeJSON(inboxURL, inbox)
    }
    /// Documents with a text file from another device (being taken in here, or about to be): the page leaves
    /// these alone rather than reading the PDF itself.
    func handled(_ all: [String: Entry]) -> [String] {
        fileLock.lock()
        let rejected: [String: String] = readJSON(rejectedURL, [:])
        fileLock.unlock()
        var out: [String] = []
        for (path, e) in all where Self.isDocument(path) {
            guard let side = side(e, all) else { continue }
            if rejected[path] == Self.mark(e, side) { continue }
            out.append(path)
        }
        return out
    }

    /// A document and its text file as they are now (a text file that didn't fit is tried again once either changes).
    static func mark(_ doc: Entry, _ side: Entry) -> String { "\(doc.size)/\(side.size)/\(Int(side.mtime))" }

    // MARK: taking documents in

    private var cancelled = false
    private var askedDownload: [String: Date] = [:]
    private var stateAsked: Date?
    private var bgTask: UIBackgroundTaskIdentifier = .invalid // main thread only

    private func endBackgroundTask() {
        if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask); bgTask = .invalid }
    }

    /// Runs a sync soon. One at a time, and however many times it's asked for meanwhile, one more run covers them.
    private var queued = false // (under lock)
    func kick() {
        lock.lock()
        if queued { lock.unlock(); return }
        queued = true
        lock.unlock()
        work.async {
            self.lock.lock(); self.queued = false; self.lock.unlock()
            self.cancelled = false
            // switching apps mid-document: iOS gives a little time to finish it
            DispatchQueue.main.sync {
                if self.bgTask != .invalid { return }
                self.bgTask = UIApplication.shared.beginBackgroundTask(withName: "iCloud sync") { [weak self] in
                    self?.cancelled = true
                    self?.endBackgroundTask()
                }
            }
            self.runOnce()
            DispatchQueue.main.async { self.endBackgroundTask() }
        }
    }

    /// One pass: every document with a text file that this device doesn't have yet is taken in, one at a time.
    /// Returns whether there's more on its way (text files or the library file still downloading). Work queue only.
    @discardableResult private func runOnce() -> Bool {
        guard cloudOn, switching == nil else { return false }
        // not until the page has said what it already has (the first start of this version): otherwise a device
        // that already has every document would take them all in again
        fileLock.lock()
        let started = fm.fileExists(atPath: knownURL.path)
        let known = Set(readJSON(knownURL, [] as [String]))
        let inbox: [[String: Any]] = readJSON(inboxURL, [])
        let waiting = Set(inbox.compactMap { $0["path"] as? String }), waitingIds = Set(inbox.compactMap { $0["id"] as? String })
        let ids: [String: String] = readJSON(idsURL, [:])
        var rejected: [String: String] = readJSON(rejectedURL, [:])
        fileLock.unlock()
        guard started else { return false }
        // the app was closed while taking this document in last time: its half-written text goes, and it's tried
        // again. If that happens twice, it's set aside and the page reads it itself instead, so it can never take
        // the app down on every start (once can just be you closing the app)
        let cur: [String: String] = readJSON(currentURL, [:])
        var tries: [String: Int] = [:]
        if let path = cur["path"] {
            if let id = cur["id"], !waitingIds.contains(id) { try? store.remove([id]) }
            let n = (Int(cur["tries"] ?? "") ?? 0) + 1
            if n >= 2 {
                rejected[path] = cur["mark"] ?? ""
                fileLock.lock(); writeJSON(rejectedURL, rejected); fileLock.unlock()
            } else { tries[path] = n }
            try? fm.removeItem(at: currentURL)
        }
        let (all, stillGathering) = entries()
        var more = stillGathering

        // the library's order and folders, as your other devices have them
        var state: [String: Any] = [:]
        if let s = all[Self.stateFile] {
            settleConflicts(s.url)
            if !s.here { try? fm.startDownloadingUbiquitousItem(at: s.url) }
            if s.here || s.stale { // (the copy from a moment ago will do until the newest is down)
                state = (try? Data(contentsOf: s.url)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            } else {
                // it's tiny and decides the order: wait for it, but not for ever
                if stateAsked == nil { stateAsked = Date() }
                if Date().timeIntervalSince(stateAsked!) < 20 { again(in: 6); return true }
            }
        }
        let placed = state["docs"] as? [String: [String: Any]] ?? [:]

        var todo: [(doc: Entry, side: Entry)] = []
        for (path, e) in all where Self.isDocument(path) && !known.contains(path) && !waiting.contains(path) {
            guard let side = side(e, all) else { continue }
            if rejected[path] == Self.mark(e, side) { continue }
            if !side.here { // the text file is on its way: asked for now, taken in when it's here
                try? fm.startDownloadingUbiquitousItem(at: side.url)
                more = true
                continue
            }
            todo.append((e, side))
        }
        // in the order your other devices have them, then by name
        let order = { (p: String) -> Double in (placed[p]?["order"] as? NSNumber)?.doubleValue ?? .infinity }
        todo.sort { a, b in
            let x = order(a.doc.path), y = order(b.doc.path)
            return x != y ? x < y : a.doc.path.localizedStandardCompare(b.doc.path) == .orderedAscending
        }

        let total = todo.count
        var done = 0
        if total > 0 { progress(["done": 0, "total": total]) }
        for job in todo {
            if cancelled { return true }
            fileLock.lock()
            let taken = (readJSON(knownURL, [] as [String])).contains(job.doc.path) // (the page has started on it itself meanwhile)
            fileLock.unlock()
            if taken { continue }
            let id = ids[job.doc.path] ?? UUID().uuidString.lowercased()
            writeJSON(currentURL, ["path": job.doc.path, "id": id, "mark": Self.mark(job.doc, job.side), "tries": String(tries[job.doc.path] ?? 0)])
            defer { try? fm.removeItem(at: currentURL) }
            autoreleasepool {
                switch ingest(job.side.url, id: id, doc: job.doc, placed: placed[job.doc.path]) {
                case .ok(let item):
                    addToInbox(item)
                    done += 1
                    progress(["done": done, "total": total, "name": (job.doc.path as NSString).lastPathComponent])
                case .unusable:
                    // not this version's text (or not readable text): the page reads this document itself
                    rejected[job.doc.path] = Self.mark(job.doc, job.side)
                    fileLock.lock(); writeJSON(rejectedURL, rejected); fileLock.unlock()
                    progress(["done": done, "total": total, "rejected": job.doc.path])
                case .later:
                    more = true
                }
            }
        }
        if total > 0 { progress(["done": done, "total": total, "finished": !more]) }

        // the documents themselves come down from iCloud in the background (iOS does that even while Findly is
        // closed); pages opened before theirs has arrived fetch it there and then
        // (asked for again after a while: one that failed, on a bad connection say, was never asked for twice)
        for (path, e) in all where !e.here && Self.isDocument(path) && (askedDownload[path].map { Date().timeIntervalSince($0) > 900 } ?? true) {
            askedDownload[path] = Date()
            try? fm.startDownloadingUbiquitousItem(at: e.url)
        }
        return more
    }

    private var agains = false // (under lock)
    private func again(in s: Double) {
        lock.lock(); let due = agains; agains = true; lock.unlock()
        if due { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + s) { [weak self] in
            guard let self = self else { return }
            self.lock.lock(); self.agains = false; self.lock.unlock()
            self.kick()
        }
    }

    /// Two devices saved the library file at the same moment: iCloud keeps one and sets the other aside. Nothing is
    /// lost (each device puts its own later changes back, see libstate.js), so the one set aside can go.
    private func settleConflicts(_ url: URL) {
        guard let others = NSFileVersion.unresolvedConflictVersionsOfItem(at: url), !others.isEmpty else { return }
        for v in others { v.isResolved = true }
        try? NSFileVersion.removeOtherVersionsOfItem(at: url)
    }

    private func progress(_ d: [String: Any]) {
        guard let cb = onProgress else { return }
        DispatchQueue.main.async { cb(d) }
    }

    /// Reads one document's text file and puts its pages in the search database. → what the page needs to list it.
    private enum Ingest { case ok([String: Any]), unusable, later }

    /// Takes one document in from the text file another device left for it, the way a backup is read: a piece of
    /// the file at a time, its pages saved a couple of hundred at a time. The whole text is never in memory, however
    /// long the document (a whole FAR or AIM is fine).
    /// The file is the page's JSON.stringify({ v, name, size, meta, pages: [...] }): everything before "pages" is
    /// small and read as JSON; the pages are then read one string at a time.
    private func ingest(_ side: URL, id: String, doc: Entry, placed: [String: Any]?) -> Ingest {
        guard let h = try? FileHandle(forReadingFrom: side) else { return .later } // gone again: next time
        defer { try? h.close() }
        let marker = Data("\"pages\":[".utf8)
        var head = Data(), rest = Data()
        var found = false
        while !found {
            guard let chunk = try? h.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
            head.append(chunk)
            if let r = head.range(of: marker) {
                rest = head.subdata(in: r.upperBound..<head.endIndex)
                head = head.subdata(in: head.startIndex..<r.lowerBound)
                found = true
            } else if head.count > 8 << 20 { return .unusable }
        }
        guard found else { return .unusable }
        head.append(Data("\"pages\":[]}".utf8))
        guard let sc = (try? JSONSerialization.jsonObject(with: head)) as? [String: Any] else { return .unusable }
        let name = (doc.path as NSString).lastPathComponent
        let scSize = (sc["size"] as? NSNumber)?.intValue ?? 0
        if doc.size > 0 && scSize > 0 && doc.size != scSize { return .unusable } // text of a different version
        if let n = sc["name"] as? String, n != name { return .unusable }

        var lens: [Int] = []
        var opening = ""
        var batch: [String] = []
        var saved = 0
        var failed = false, bad = false
        var tok = Data()
        var inStr = false, esc = false, ended = false
        func flush() {
            guard !batch.isEmpty, !failed else { return }
            if (try? store.put(id, batch, start: saved == 0 ? nil : saved)) != nil { saved += batch.count } else { failed = true }
            batch.removeAll(keepingCapacity: true)
        }
        func emit() {
            guard let t = Self.string(tok) else { failed = true; bad = true; return }
            lens.append(t.utf16.count)
            if opening.isEmpty && lens.count <= 4 && !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { opening = String(t.prefix(1200)) }
            batch.append(t)
            if batch.count >= 200 { flush() }
        }
        func feed(_ d: Data) {
            d.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
                var i = 0, from = inStr ? 0 : -1
                while i < p.count && !ended && !failed {
                    let b = p[i]
                    if inStr {
                        if esc { esc = false }
                        else if b == 0x5C { esc = true } // backslash
                        else if b == 0x22 { // the closing quote: one page
                            tok.append(contentsOf: UnsafeRawBufferPointer(rebasing: p[from...i]))
                            inStr = false
                            emit()
                            tok.removeAll(keepingCapacity: true)
                            from = -1
                        }
                    } else if b == 0x22 { inStr = true; from = i }
                    else if b == 0x5D { ended = true } // ] — the last page
                    i += 1
                }
                if inStr && from >= 0 && from < p.count { tok.append(contentsOf: UnsafeRawBufferPointer(rebasing: p[from..<p.count])) }
            }
        }
        feed(rest)
        rest = Data()
        while !ended && !failed {
            if cancelled { try? store.remove([id]); return .later }
            var more = false
            autoreleasepool {
                if let chunk = try? h.read(upToCount: 1 << 20), !chunk.isEmpty { feed(chunk); more = true }
            }
            if !more { break }
        }
        flush()
        if failed || !ended || lens.isEmpty {
            try? store.remove([id])
            // (the database being busy is tried again next time; text that can't be read never will be)
            return failed && !bad ? .later : .unusable
        }
        var item: [String: Any] = [
            "id": id, "path": doc.path, "name": name, "size": doc.size > 0 ? doc.size : scSize,
            "meta": Self.clean(sc["meta"]) ?? [String: Any](), "lens": lens, "opening": opening,
        ]
        if let p = placed {
            if let o = p["order"] { item["order"] = o }
            if let f = p["folderId"], !(f is NSNull) { item["folderId"] = f }
            if let e = p["enabled"] { item["enabled"] = e }
        }
        return .ok(item)
    }

    /// JSON without nulls (they don't cross to the page cleanly; a missing value means the same there).
    static func clean(_ v: Any?) -> Any? {
        guard let v = v, !(v is NSNull) else { return nil }
        if let d = v as? [String: Any] { return d.compactMapValues { clean($0) } }
        if let a = v as? [Any] { return a.compactMap { clean($0) } }
        return v
    }

    /// A JSON string. Text from a PDF can hold half of a two-part character (an emoji cut in two): JSON readers here
    /// refuse the whole string over it, and the document with it, so the half is replaced.
    static func string(_ d: Data) -> String? {
        if let t = (try? JSONSerialization.jsonObject(with: d, options: .fragmentsAllowed)) as? String { return t }
        let hi = "\\\\u[dD][89abAB][0-9a-fA-F]{2}", lo = "\\\\u[dD][c-fC-F][0-9a-fA-F]{2}"
        let fixed = String(decoding: d, as: UTF8.self).replacingOccurrences(of: "\(hi)(?!\(lo))|(?<!\(hi))\(lo)", with: "\u{FFFD}", options: .regularExpression)
        return (try? JSONSerialization.jsonObject(with: Data(fixed.utf8), options: .fragmentsAllowed)) as? String
    }

    // MARK: sharing the text read here

    private let store = ISTextStore.shared
    private let shareQ = DispatchQueue(label: "findly.cloudshare", qos: .utility)

    /// Leaves the text of a document read on this device for the others, straight from the search database, a page at
    /// a time (it used to be put together in the web page: a whole FAR/AIM at once was enough to have iOS stop the app).
    /// → whether it was needed.
    func share(id: String, name: String, size: Int, meta: [String: Any], _ done: @escaping (Bool, Error?) -> Void) {
        shareQ.async {
            guard self.cloudOn, let root = self.docsURL else { return done(false, nil) }
            let all = self.entries().items
            if all[Self.sideKey(name, size)] != nil { return done(false, nil) }
            // (one from an older version, for this very file, does as well)
            if let old = all[Self.oldSideKey(name)], old.here, self.sideSize(old.url) == size { return done(false, nil) }
            let tmp = self.fm.temporaryDirectory.appendingPathComponent("side-\(id).json")
            defer { try? self.fm.removeItem(at: tmp) }
            do {
                self.fm.createFile(atPath: tmp.path, contents: nil)
                let h = try FileHandle(forWritingTo: tmp)
                defer { try? h.close() }
                var head = try JSONSerialization.data(withJSONObject: ["v": 1, "name": name, "size": size, "meta": meta] as [String: Any])
                head.removeLast() // the closing brace: the pages go in before it
                head.append(Data(",\"pages\":[".utf8))
                var buf = head
                var n = 0
                var failed: Error?
                try self.store.eachPage(id) { t in
                    do {
                        if n > 0 { buf.append(0x2C) }
                        buf.append(try JSONSerialization.data(withJSONObject: t, options: .fragmentsAllowed))
                        n += 1
                        if buf.count > 1 << 20 { try h.write(contentsOf: buf); buf.removeAll(keepingCapacity: true) }
                        return true
                    } catch { failed = error; return false }
                }
                if let e = failed { throw e }
                if n == 0 { return done(false, nil) }
                buf.append(Data("]}".utf8))
                try h.write(contentsOf: buf)
                try h.close()
                try Self.place(tmp, at: root.appendingPathComponent(Self.sideKey(name, size)))
                done(true, nil)
            } catch { done(false, error) }
        }
    }
    /// The size of the document a text file was made from (it's near the start of the file).
    private func sideSize(_ url: URL) -> Int? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 4096) else { return nil }
        let t = String(decoding: d, as: UTF8.self)
        guard let r = t.range(of: "\"size\":[0-9]+", options: .regularExpression) else { return nil }
        return Int(t[r].dropFirst(7))
    }

    /// Puts a finished file in its place in one step. (Written there piece by piece, iCloud would start sending it
    /// half done, and your other devices would get a broken document.)
    static func place(_ tmp: URL, at dest: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        var err: NSError?, failed: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: dest, options: .forReplacing, error: &err) { u in
            do {
                // (a rename takes the old one's place in a single step: there's never a moment without a file there, which
                // iCloud would pass on to your other devices as a deletion)
                if rename(tmp.path, u.path) == 0 { return }
                if fm.fileExists(atPath: u.path) { try fm.removeItem(at: u) }
                try fm.moveItem(at: tmp, to: u)
            } catch { failed = error }
        }
        if let e = failed ?? err { throw e }
    }

    /// Text in the search database that belongs to no document any more (the app was closed at a bad moment): removed,
    /// unless it's of a document on its way to the page. `ids` are the ones the page doesn't know.
    func sweep(_ ids: [String]) {
        // (which ones are on their way is settled right now: the page takes them in a moment later, and by the time the
        // sync has finished what it's doing they'd look like nobody's)
        fileLock.lock()
        var keep = Set((readJSON(inboxURL, [] as [[String: Any]])).compactMap { $0["id"] as? String })
        fileLock.unlock()
        if let id = (readJSON(currentURL, [:] as [String: String]))["id"] { keep.insert(id) }
        let gone = ids.filter { !keep.contains($0) }
        if !gone.isEmpty { DispatchQueue.global(qos: .utility).async { try? self.store.remove(gone) } }
    }

    // MARK: in the background

    /// Called from application(_:didFinishLaunchingWithOptions:) (iOS requires it there).
    func registerBackground() {
        for id in [Self.refreshTask, Self.processingTask] {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { [weak self] task in self?.handle(task) }
        }
        // a launch (in the background or not): iCloud on by default, a move between iCloud and this device carries on
        // where it stopped, and with iCloud on, start listening and catch up
        work.async {
            self.findContainer()
            self.applyDefault()
            self.resumeSwitch()
            guard UserDefaults.standard.bool(forKey: Self.cloudKey) else { return }
            DispatchQueue.main.async { if self.cloudOn { self.watch(); self.kick() } }
        }
    }

    /// Asks iOS to wake Findly to sync (when the switch is on); called on going to the background.
    func schedule() {
        guard backgroundOn, UserDefaults.standard.bool(forKey: Self.cloudKey) else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshTask)
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.processingTask)
            return
        }
        let r = BGAppRefreshTaskRequest(identifier: Self.refreshTask)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(r)
        let p = BGProcessingTaskRequest(identifier: Self.processingTask)
        p.requiresNetworkConnectivity = true
        p.requiresExternalPower = false
        try? BGTaskScheduler.shared.submit(p)
    }

    private func handle(_ task: BGTask) {
        schedule() // and the next one
        guard backgroundOn, UserDefaults.standard.bool(forKey: Self.cloudKey) else { task.setTaskCompleted(success: true); return }
        task.expirationHandler = { [weak self] in self?.cancelled = true }
        let long = task is BGProcessingTask
        work.async {
            self.cancelled = false
            self.findContainer()
            DispatchQueue.main.sync { self.watch() }
            // a few rounds: text files on their way down from iCloud are taken in as they arrive
            let until = Date().addingTimeInterval(long ? 8 * 60 : 25)
            while !self.cancelled && Date() < until {
                if !self.runOnce() { break }
                Thread.sleep(forTimeInterval: long ? 5 : 3)
            }
            task.setTaskCompleted(success: !self.cancelled)
        }
    }

    // MARK: turning iCloud on and off without losing anything

    /// "on" / "off" while the library is being moved to match the switch (nil otherwise).
    var switching: String? { UserDefaults.standard.string(forKey: Self.switchKey) }
    private let switchQ = DispatchQueue(label: "findly.cloudswitch", qos: .userInitiated)
    private var switchRunning = false // (under lock)
    private var local: URL { fm.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    private var movedURL: URL { support.appendingPathComponent("findly-cloud-moved.json") }
    private var currentURL: URL { support.appendingPathComponent("findly-cloud-current.json") }

    /// iCloud sync starts on: the first time iCloud Drive is there and the switch has never been touched, the
    /// library goes into iCloud Drive › Findly (and background sync is on by default too).
    func applyDefault() {
        findContainer()
        lock.lock()
        let fresh = UserDefaults.standard.object(forKey: Self.cloudKey) == nil && switching == nil && _docs != nil
        if fresh { UserDefaults.standard.set("on", forKey: Self.switchKey) } // (decided at once: the page sees it)
        lock.unlock()
        if fresh { resumeSwitch() }
    }

    /// Turns iCloud on or off. The library is moved first and the switch flips once everything is across:
    /// on, documents on this device move into iCloud Drive › Findly (moved, not copied: iCloud uploads them);
    /// off, everything in iCloud Drive › Findly is copied onto this device (On My iPhone › Findly), downloading
    /// what isn't here yet, and the iCloud copy stays for your other devices. Turning it back mid-way just reverses.
    func startSwitch(on: Bool) {
        UserDefaults.standard.set(on ? "on" : "off", forKey: Self.switchKey)
        resumeSwitch()
    }

    func resumeSwitch() {
        guard switching != nil else { return }
        lock.lock()
        if switchRunning { lock.unlock(); return }
        switchRunning = true
        lock.unlock()
        switchQ.async {
            // (a switch flipped back mid-way is picked up by the next round)
            while let dir = self.switching {
                self.runSwitch(dir)
            }
            self.lock.lock(); self.switchRunning = false; self.lock.unlock()
        }
    }

    /// The documents in a folder (not Findly's own files, the note, or Inbox): rel path -> (url, size, here).
    private func documents(in root: URL) -> [String: (url: URL, size: Int, here: Bool)] {
        var out: [String: (url: URL, size: Int, here: Bool)] = [:]
        let base = canon(root) + "/"
        let relOf = { (u: URL) -> String? in let p = self.canon(u); return p.hasPrefix(base) ? String(p.dropFirst(base.count)).precomposedStringWithCanonicalMapping : nil }
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .isDirectoryKey]
        guard let walk = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsPackageDescendants]) else { return out }
        for case let url as URL in walk {
            let name = url.lastPathComponent
            if name == "Inbox" { walk.skipDescendants(); continue }
            if name.hasPrefix(".") {
                if name.hasSuffix(".icloud") {
                    let real = url.deletingLastPathComponent().appendingPathComponent(String(name.dropFirst().dropLast(7)))
                    if let r = relOf(real), out[r] == nil { out[r] = (real, placeholderSize(url), false) }
                } else if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { walk.skipDescendants() }
                continue
            }
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true, let r = relOf(url) else { continue }
            if r == "Put documents here.txt" || r.hasPrefix("Backups/") { continue } // (a backup stays where it was made)
            out[r] = (url, v.fileSize ?? 0, v.isUbiquitousItem != true || v.ubiquitousItemDownloadingStatus == .current)
        }
        // iCloud also knows about files this device hasn't seen yet
        if canon(root) == docsURL.map({ canon($0) }) {
            lock.lock(); let known = snap; lock.unlock()
            for (r, e) in known where out[r] == nil && !r.hasPrefix(".") && !r.contains("/.") && !r.hasPrefix("Inbox/") && !r.hasPrefix("Backups/") {
                out[r] = (e.url, e.size, e.here)
            }
        }
        return out
    }

    private func freeURL(_ url: URL) -> URL {
        let dir = url.deletingLastPathComponent(), ext = url.pathExtension, base = url.deletingPathExtension().lastPathComponent
        var u = url, n = 2
        while fm.fileExists(atPath: u.path) {
            u = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return u
    }

    private func switchProgress(_ ev: String, _ d: [String: Any]) {
        guard let cb = onSwitch else { return }
        DispatchQueue.main.async { cb(ev, d) }
    }

    /// One round of moving the library for the switch. Switch queue only.
    private func runSwitch(_ dir: String) {
        let on = dir == "on"
        guard let cloud = docsURL else {
            // iCloud Drive went away: nothing to move to or from; the switch stays as it was
            UserDefaults.standard.removeObject(forKey: Self.switchKey)
            switchProgress("cloudSwitched", ["on": cloudOn, "error": "iCloud Drive isn't available right now"])
            return
        }
        DispatchQueue.main.sync { self.watch() } // (to see what's in iCloud but not on this device yet)
        let from = on ? local : cloud, to = on ? cloud : local
        var moved: [String: String] = [:]
        var failed = 0
        var attempts = 0
        while true {
            if switching != dir { return } // switched back: the next round goes the other way
            let src = documents(in: from)
            let dst = documents(in: to)
            // off: what's already copied here and unchanged needn't be copied again
            let todo = src.filter { r, e in !(dst[r].map { $0.size == e.size } ?? false) }.sorted { $0.key < $1.key }
            let total = src.count
            var done = total - todo.count
            var waitingFor = 0, copied = 0
            failed = 0
            switchProgress("cloudSwitch", ["on": on, "done": done, "total": total])
            for (r, e) in todo {
                if switching != dir { return }
                if !on && !e.here { // in iCloud only: downloaded first (iOS carries on with it in the background)
                    try? fm.startDownloadingUbiquitousItem(at: e.url)
                    waitingFor += 1
                    continue
                }
                autoreleasepool {
                    var dest = to.appendingPathComponent(r)
                    try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if !on && fm.fileExists(atPath: dest.path) {
                        // an older copy left on this device: the library's current one (from iCloud) replaces it
                        try? fm.removeItem(at: dest)
                    } else if fm.fileExists(atPath: dest.path) { // a different document of the same name is already there
                        dest = freeURL(dest)
                        let folder = (r as NSString).deletingLastPathComponent
                        moved[r] = folder.isEmpty ? dest.lastPathComponent : folder + "/" + dest.lastPathComponent
                    }
                    var ok = false
                    if on {
                        // into iCloud: a move on this device (iCloud uploads it from there)
                        ok = (try? fm.setUbiquitous(true, itemAt: e.url, destinationURL: dest)) != nil
                    } else {
                        // onto this device: a copy, so your other devices keep theirs (on the same disk, a copy
                        // takes no extra space until one of them changes)
                        var err: NSError?
                        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: e.url, options: [.withoutChanges], error: &err) { u in
                            ok = (try? self.fm.copyItem(at: u, to: dest)) != nil
                        }
                    }
                    if ok { done += 1; copied += 1 } else { failed += 1 }
                    switchProgress("cloudSwitch", ["on": on, "done": done, "total": total, "name": (r as NSString).lastPathComponent])
                }
            }
            if !moved.isEmpty {
                fileLock.lock()
                let had: [String: String] = readJSON(movedURL, [:])
                writeJSON(movedURL, had.merging(moved) { _, new in new })
                fileLock.unlock()
                moved = [:]
            }
            // done once a round finds nothing left to do (one more look catches anything added meanwhile)
            if waitingFor == 0 && (todo.isEmpty || copied == 0) { break }
            if waitingFor == 0 { continue }
            // waiting on downloads from iCloud: look again in a moment (offline, this waits until it's back;
            // nothing changes until everything is here)
            switchProgress("cloudSwitch", ["on": on, "done": done, "total": total, "waiting": waitingFor])
            attempts += 1
            Thread.sleep(forTimeInterval: attempts < 30 ? 2 : 6)
        }
        if switching != dir { return }
        UserDefaults.standard.set(on, forKey: Self.cloudKey)
        UserDefaults.standard.removeObject(forKey: Self.switchKey)
        DispatchQueue.main.async {
            if on { self.watch() } else { self.unwatch() }
            self.schedule()
        }
        switchProgress("cloudSwitched", ["on": on, "failed": failed])
    }

    /// Documents that got a new name in the move (a different document of the same name was already there):
    /// { old path: new path }, handed over once.
    func takeMoved() -> [String: String] {
        fileLock.lock(); defer { fileLock.unlock() }
        let m: [String: String] = readJSON(movedURL, [:])
        if !m.isEmpty { try? fm.removeItem(at: movedURL) }
        return m
    }
}
