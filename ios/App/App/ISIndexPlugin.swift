import Foundation
import Capacitor

/// The page's way to the library's text and its searches (see ISTextStore, which keeps them on the iPhone).
///
/// The web page compiles a query and sends what to look for, so results are the same as everywhere else. They go
/// back as a small summary plus a binary file of hit positions (written in the cache folder and read by the page
/// directly), so even a great many hits don't pass through the bridge as JSON.
@objc(ISIndexPlugin)
public class ISIndexPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "ISIndexPlugin"
    public let jsName = "ISIndex"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "info", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "put", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "remove", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "clear", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "pages", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "openings", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "search", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "cancel", returnType: CAPPluginReturnPromise),
    ]

    private let store = ISTextStore.shared
    private let writeQ = DispatchQueue(label: "findly.index.write", qos: .userInitiated)
    private let readQ = DispatchQueue(label: "findly.index.read", qos: .userInitiated) // pages for the screen
    private let searchQ = DispatchQueue(label: "findly.index.search", qos: .userInitiated)
    private var latest: Int = 0
    private let latestLock = NSLock()

    private lazy var outDir: URL = {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("search", isDirectory: true)
        try? FileManager.default.removeItem(at: d)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private func run(_ q: DispatchQueue, _ call: CAPPluginCall, _ work: @escaping () throws -> [String: Any]) {
        q.async { do { call.resolve(try work()) } catch { call.reject(error.localizedDescription) } }
    }

    // ---------- the library ----------

    /// → { docs: { id: [characters on each page] } } — what's stored, for page counts.
    @objc func info(_ call: CAPPluginCall) { run(readQ, call) { ["docs": try self.store.lens()] } }

    /// { id, pages: [text], append: Bool } — a document's pages (replacing what was stored, unless append, which
    /// adds pages after the ones there: big documents come in parts).
    @objc func put(_ call: CAPPluginCall) {
        guard let id = call.getString("id") else { return call.reject("no id") }
        let pages = (call.getArray("pages", String.self)) ?? []
        let append = call.getBool("append") ?? false
        run(writeQ, call) {
            if !append { return ["pages": try self.store.put(id, pages, start: nil)] }
            let at = call.getInt("at") ?? 0
            return ["pages": try self.store.put(id, pages, start: at)]
        }
    }

    /// { ids: [id] }
    @objc func remove(_ call: CAPPluginCall) {
        let ids = call.getArray("ids", String.self) ?? []
        run(writeQ, call) { try self.store.remove(ids); return [:] }
    }

    @objc func clear(_ call: CAPPluginCall) { run(writeQ, call) { try self.store.clear(); return [:] } }

    /// { id, from, to } → { pages: [text] } — pages from..<to of a document.
    @objc func pages(_ call: CAPPluginCall) {
        guard let id = call.getString("id") else { return call.reject("no id") }
        let from = call.getInt("from") ?? 0, to = call.getInt("to") ?? Int(Int32.max)
        run(readQ, call) {
            var out: [String] = []
            try self.store.eachPage(id, from: from, to: to) { out.append($0); return true }
            return ["pages": out]
        }
    }

    /// → { docs: { id: the start of its first page with text } } — short descriptions of every document.
    @objc func openings(_ call: CAPPluginCall) { run(readQ, call) { ["docs": try self.store.openings()] } }

    // ---------- searching ----------

    private func node(_ o: Any?) -> ISTextStore.Node? {
        guard let d = o as? [String: Any], let type = d["type"] as? String else { return nil }
        switch type {
        case "term": return (d["idx"] as? NSNumber).map { .term($0.intValue) }
        case "and": return .and(((d["kids"] as? [Any]) ?? []).compactMap(node))
        case "or": return .or(((d["kids"] as? [Any]) ?? []).compactMap(node))
        case "not": return node(d["kid"]).map { .not($0) }
        default: return nil
        }
    }

    @objc func cancel(_ call: CAPPluginCall) {
        latestLock.lock(); latest = call.getInt("qid") ?? (latest + 1); latestLock.unlock()
        call.resolve()
    }
    private func current(_ qid: Int) -> Bool { latestLock.lock(); defer { latestLock.unlock() }; return latest == qid }

    /// { qid, ids: [doc ids, in result order], mode, dist, matchCase, whole, all, ast?, terms: [{ src, neg, color, bits, words }] }
    /// → { cancelled } | { path, docs: [{ id, pages, hits, pos }] } with the file holding, for each document in turn,
    /// Int32s: its hit pages, each page's hit count, then (unless pos is false: too many) (start, end, colour) for every hit.
    @objc func search(_ call: CAPPluginCall) {
        let qid = call.getInt("qid") ?? 0
        latestLock.lock(); latest = qid; latestLock.unlock()
        let ids = call.getArray("ids", String.self) ?? []
        let matchCase = call.getBool("matchCase") ?? false
        var terms: [ISTextStore.Term] = []
        for t in call.getArray("terms", JSObject.self) ?? [] {
            var term = ISTextStore.Term(neg: (t["neg"] as? Bool) ?? false, color: Int32((t["color"] as? NSNumber)?.intValue ?? 0),
                                        bits: ((t["bits"] as? [Any]) ?? []).compactMap { ($0 as? NSNumber)?.intValue }, lit: nil, re: nil)
            let words = ((t["words"] as? [Any]) ?? []).map { ($0 as? [Any])?.compactMap { $0 as? String } ?? [] }
            term.lit = ISTextStore.literal(words, matchCase: matchCase)
            if term.lit == nil {
                guard let src = t["src"] as? String,
                      let re = try? NSRegularExpression(pattern: src, options: matchCase ? [] : [.caseInsensitive]) else { return call.reject("bad pattern") }
                term.re = re
            }
            terms.append(term)
        }
        let query = ISTextStore.Query(mode: call.getString("mode") ?? "all", dist: max(1, call.getInt("dist") ?? 8), matchCase: matchCase,
                                      whole: call.getBool("whole") ?? false, ast: node(call.getObject("ast")), terms: terms,
                                      everyPosition: call.getBool("all") ?? false)
        run(searchQ, call) {
            guard self.current(qid), let found = try self.store.search(query, ids, current: { self.current(qid) }) else { return ["cancelled": true] }
            var out = Data()
            var summary: [[String: Any]] = []
            for f in found {
                for arr in [f.ns, f.counts, f.data ?? []] { arr.withUnsafeBufferPointer { out.append(Data(buffer: $0)) } }
                summary.append(["id": f.doc, "pages": f.ns.count, "hits": f.hits, "pos": f.data != nil])
            }
            let file = self.outDir.appendingPathComponent("q\(qid).bin")
            // older answers are gone by now
            if let old = try? FileManager.default.contentsOfDirectory(at: self.outDir, includingPropertiesForKeys: nil) {
                for u in old where u != file { try? FileManager.default.removeItem(at: u) }
            }
            try out.write(to: file)
            return ["path": file.path, "docs": summary]
        }
    }
}
