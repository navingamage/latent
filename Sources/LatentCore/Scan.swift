import Foundation

/// A photo or video that can be saved.
public struct Found: Identifiable, Sendable, Hashable {
    public enum Origin: String, Sendable, Codable {
        /// Still listed on the card.
        case onCard
        /// Put in the Trash by a Mac, which keeps the file on the card.
        case trash
        /// Erased, but the card still remembered its name.
        case erased
        /// Found by looking through the whole card.
        case searched
    }
    /// Where the file starts on the card.
    public let id: Int64
    public var name: String
    public var folder: String
    public var origin: Origin
    public var ext: String
    public var media: Media
    public var size: Int64
    public var condition: Condition
    public var date: Date?
    public var width: Int
    public var height: Int
    public var runs: [Run]
    /// The name came from the card and was not made up.
    public var hasOwnName: Bool
}

public struct ScanProgress: Sendable {
    public enum Stage: Sendable { case folders, searching, naming }
    public var stage: Stage
    public var done: Int64
    public var total: Int64
}

public struct ScanResult: Sendable {
    public var files: [Found] = []
    /// "FAT32" or "exFAT", or empty when the card has no folder list left.
    public var format = ""
    /// Files whose names are still on the card but whose place has been used again.
    public var overwritten = 0
    public var stoppedEarly = false
    public var unreadable: Int64 = 0
    public init() {}
}

/// Looks for photos and videos on a card, first in its folder lists and then everywhere else.
public final class Scanner {
    private let source: CardSource
    private let reader: Reader
    private var files: [Int64: Found] = [:]
    /// Stretches that belong to a file already found. Nothing else is looked for inside them.
    private var claimed: [(run: Run, firm: Bool)] = []
    private var overwritten = 0
    private var lost: [(volume: Volume, entry: Entry, folder: String)] = []
    private var loose: [(volume: Volume, cluster: Int, entries: [Entry], parent: Int?)] = []
    private var visited: Set<Int64> = []

    public init(_ s: CardSource) { source = s; reader = Reader(s) }

    /// Runs until it is finished, or until `progress` returns false. `found` hears of each file as it turns up.
    /// Names may still improve, so use the files in the result once there is one.
    public func run(progress: (ScanProgress) -> Bool = { _ in true }, found: (Found) -> Void = { _ in }) throws -> ScanResult {
        var out = ScanResult()
        let volumes = try Volume.find(reader)
        out.format = volumes.first?.kind.rawValue ?? ""
        _ = progress(ScanProgress(stage: .folders, done: 0, total: source.size))
        var erased: [(Volume, Entry, String)] = []
        for v in volumes { try walk(v, v.rootEntries(), "", trash: false, &erased) }
        for f in files.values.sorted(by: { $0.id < $1.id }) { found(f) }
        for (v, e, folder) in erased {
            guard progress(ScanProgress(stage: .folders, done: 0, total: source.size)) else { out.stoppedEarly = true; break }
            if let f = try judge(v, e, folder) { add(f); found(f) }
        }
        if !out.stoppedEarly { out.stoppedEarly = try !sweep(volumes, progress, found) }
        _ = progress(ScanProgress(stage: .naming, done: source.size, total: source.size))
        try name()
        out.files = files.values.sorted { ($0.folder, $0.name, $0.id) < ($1.folder, $1.name, $1.id) }
        out.overwritten = overwritten
        out.unreadable = source.unreadable.reduce(0) { $0 + $1.count }
        for i in out.files.indices where source.hasHoles(out.files[i]) { out.files[i].condition = .damaged }
        return out
    }

    // MARK: Folders

    private static let photoTypes: Set<String> = ["jpg", "jpeg", "heic", "heif", "hif", "avif", "png", "gif", "webp", "tif", "tiff", "dng", "cr2", "cr3", "nef", "nrw", "arw", "sr2", "raf", "orf", "ori", "rw2", "rwl", "pef", "srw", "gpr", "iiq", "3fr", "fff", "mpo", "insp"]
    private static let videoTypes: Set<String> = ["mp4", "mov", "m4v", "avi", "mts", "m2ts", "lrv", "insv", "360", "3gp", "braw", "crm"]
    static func media(_ name: String) -> Media? {
        let e = (name as NSString).pathExtension.lowercased()
        return photoTypes.contains(e) ? .photo : videoTypes.contains(e) ? .video : nil
    }

    private func walk(_ v: Volume, _ list: [Entry], _ path: String, trash: Bool, _ erased: inout [(Volume, Entry, String)], depth: Int = 0) throws {
        for e in list where !e.name.hasPrefix("._") {
            let inTrash = trash || e.name == ".Trashes"
            if e.isFolder {
                guard depth < 24, v.valid(e.cluster), visited.insert(v.offset(e.cluster)).inserted else { continue }
                if e.deleted {
                    // Believe an erased folder only if its list is still where it was.
                    guard !v.used[e.cluster], v.looksLikeFolder(try reader.read(v.offset(e.cluster), 2048)[...]) else { continue }
                } else { v.claim(e) }
                try walk(v, v.entries(in: e).map { var x = $0; x.deleted = x.deleted || e.deleted; return x }, path.isEmpty ? e.name : path + "/" + e.name, trash: inTrash, &erased, depth: depth + 1)
            } else if e.deleted {
                if e.size > 0, v.valid(e.cluster), Self.media(e.name) != nil { erased.append((v, e, path)) }
            } else {
                v.claim(e)
                guard let m = Self.media(e.name), e.size > 0, v.valid(e.cluster) else { continue }
                let b = e.onePiece ? v.straight(from: e.cluster, limit: e.size) : v.chain(from: e.cluster, limit: e.size)
                let whole = b.reach(e.size) == e.size
                add(Found(id: v.offset(e.cluster), name: e.name, folder: Self.clean(path), origin: inTrash ? .trash : .onCard, ext: (e.name as NSString).pathExtension.lowercased(), media: m, size: b.reach(e.size), condition: whole ? .likely : .damaged, date: e.date, width: 0, height: 0, runs: b.runs(e.size), hasOwnName: true))
            }
        }
    }

    private static func clean(_ path: String) -> String { path.split(separator: "/").filter { $0 != ".Trashes" && Int($0) ?? 0 < 500 }.joined(separator: "/") }

    /// Works out whether an erased file's contents are still there.
    private func judge(_ v: Volume, _ e: Entry, _ folder: String, fresh: Bool = false) throws -> Found? {
        guard !v.used[e.cluster] else { lost.append((v, e, folder)); return nil }
        var best: (Parsed, Body)?
        for b in paths(v, e.cluster, onePiece: e.onePiece, limit: e.size) {
            let head = try b.read(0, 512)
            guard head.count == 512, let f = Format.at(head[...]), let p = try Parser.parse(b, f, size: e.size) else { continue }
            // A much shorter file here is a different one, written over the start of this one.
            if p.condition == .whole, e.size - p.length > 4 << 20 { continue }
            if best == nil || p.condition < best!.0.condition { best = (p, b) }
            if p.condition != .damaged { break }
        }
        guard let (p, b) = best else { lost.append((v, e, folder)); return nil }
        let n = b.reach(e.size)
        return Found(id: v.offset(e.cluster), name: e.name, folder: Self.clean(folder), origin: .erased, ext: p.ext, media: p.media, size: n, condition: n < e.size ? .damaged : p.condition, date: p.date ?? e.date, width: p.width, height: p.height, runs: b.runs(n), hasOwnName: true)
    }

    /// The ways a file starting here could carry on, best guess first.
    private func paths(_ v: Volume, _ c: Int, onePiece: Bool = false, limit: Int64 = .max) -> [Body] {
        if onePiece { return [v.straight(from: c, limit: limit), v.free(from: c, limit: limit)] }
        return (v.hasChain(c) ? [v.chain(from: c, limit: limit)] : []) + [v.free(from: c, limit: limit)]
    }

    private func add(_ f: Found, firm: Bool = true) {
        files[f.id] = f
        if f.condition != .damaged || f.origin == .onCard || f.origin == .trash { claimed += f.runs.map { ($0, firm) } }
    }

    // MARK: Everywhere else

    private func sweep(_ volumes: [Volume], _ progress: (ScanProgress) -> Bool, _ found: (Found) -> Void) throws -> Bool {
        let step = 1 << 20
        var at: Int64 = 0, skip: Int64 = 0
        claimed.sort { $0.run.at < $1.run.at }
        while at < source.size {
            guard progress(ScanProgress(stage: .searching, done: at, total: source.size)) else { return false }
            // Stop at the edges of each volume, where the grid that files sit on changes.
            let edge = volumes.flatMap { [$0.dataStart, $0.dataEnd] }.filter { $0 > at }.min() ?? .max
            let end = min(at + Int64(step), source.size, edge)
            claimed.removeAll { $0.run.end <= at }
            let v = volumes.first { at >= $0.dataStart && at < $0.dataEnd }
            // Nothing to read where files that are still there, or already found, fill the whole stretch.
            if covered(at, end, v) { at = end; continue }
            let d = try reader.read(at, Int(end - at))
            var i = 0
            while i + 512 <= d.count {
                let here = at + Int64(i)
                defer { i += 512 }
                if here < skip { continue }
                let first = d[i]
                let c = v?.cluster(here), aligned = c != nil && here == v!.offset(c!)
                if aligned, let v, let c {
                    if v.used[c] { skip = here + Int64(v.clusterSize); continue }
                    if first != 0, v.looksLikeFolder(d[i..<min(i + 2048, d.count)]), visited.insert(here).inserted {
                        let all = try reader.read(here, v.clusterSize)
                        loose.append((v, c, v.entries(all, all: true), first == 0x2E ? all.le16(32 + 20) << 16 | all.le16(32 + 26) : nil))
                        continue
                    }
                }
                guard let f = Format.at(d[i..<i + 512]), files[here] == nil else { continue }
                let inside = claimed.first { $0.run.at <= here && here < $0.run.end }
                if inside?.firm == true { continue }
                if !aligned, let v, let c, v.used[c] { continue }
                let bodies = aligned ? paths(v!, c!) : [Body(reader, [Run(at: here, count: source.size - here)])]
                var best: (Parsed, Body)?
                for b in bodies {
                    guard let p = try Parser.parse(b, f) else { continue }
                    if best == nil || p.condition < best!.0.condition { best = (p, b) }
                    if p.condition == .whole { break }
                }
                guard let (p, b) = best else { continue }
                // Off the card's own grid, or inside another file, only something complete is believable.
                if !aligned && v != nil || inside != nil, p.condition != .whole { continue }
                let item = Found(id: here, name: "", folder: "", origin: .searched, ext: p.ext, media: p.media, size: p.length, condition: p.condition, date: p.date, width: p.width, height: p.height, runs: b.runs(p.length), hasOwnName: false)
                add(item, firm: p.endIsSure || p.media == .photo || p.ext == "mts")
                found(item)
                if p.condition != .damaged, p.endIsSure || p.media == .photo, let r = item.runs.first { skip = r.end }
            }
            at = max(end, skip / Int64(step) * Int64(step))
        }
        return true
    }

    private func covered(_ a: Int64, _ b: Int64, _ v: Volume?) -> Bool {
        if claimed.contains(where: { $0.firm && $0.run.at <= a && $0.run.end >= b }) { return true }
        guard let v, b <= v.dataEnd, let c = v.cluster(a), let e = v.cluster(b - 1) else { return false }
        return (c...e).allSatisfy { v.used[$0] }
    }

    // MARK: Names

    /// Folder lists found loose on the card, as after formatting, still know what the files were called.
    private func name() throws {
        var folders: [Int64: (name: String, parent: Int64?)] = [:]
        for l in loose { for e in l.entries where e.isFolder && l.volume.valid(e.cluster) { folders[l.volume.offset(e.cluster)] = (e.name, l.volume.offset(l.cluster)) } }
        func path(_ at: Int64) -> String {
            var out: [String] = [], k: Int64? = at
            while let c = k, let f = folders[c], out.count < 16 { out.insert(f.name, at: 0); k = f.parent }
            // Every camera keeps its numbered folders, such as 100CANON, in one called DCIM.
            if let top = out.first, top.range(of: "^[1-9]\\d\\d[A-Z0-9_]{5}$", options: .regularExpression) != nil { out.insert("DCIM", at: 0) }
            return out.joined(separator: "/")
        }
        func take(_ f: Found, _ e: Entry, _ folder: String) {
            var f = f
            f.name = e.name
            f.folder = Self.clean(folder)
            f.hasOwnName = true
            if f.date == nil { f.date = e.date }
            files[f.id] = f
        }
        for l in loose {
            let folder = path(l.volume.offset(l.cluster))
            for e in l.entries where !e.isFolder && e.size > 0 && l.volume.valid(e.cluster) && Self.media(e.name) != nil && !e.name.hasPrefix("._") {
                let old = files[l.volume.offset(e.cluster)]
                if let old, old.hasOwnName { continue }
                // Knowing the true size settles where a file ends, which some formats never say.
                let before = (lost.count, overwritten)
                if let f = try judge(l.volume, e, folder), old == nil || f.condition <= old!.condition || old!.condition != .whole { files[f.id] = f } else if let old, old.size <= e.size { take(old, e, folder) }
                if old != nil { (overwritten) = before.1; lost.removeLast(lost.count - before.0) }
            }
        }
        // Windows forgets half of where an erased file began. What is left, with its size, is enough to match it up.
        for (v, e, folder) in lost {
            let hits = files.values.filter { !$0.hasOwnName && $0.size <= e.size && e.size - $0.size < 1 << 16 && (v.cluster($0.id) ?? -1) & 0xFFFF == e.cluster & 0xFFFF && Self.media(e.name) == $0.media }
            if hits.count == 1 { take(hits[0], e, folder) } else { overwritten += 1 }
        }
        lost = []
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        var n = [Media.photo: 0, .video: 0]
        for k in files.keys.sorted() where !files[k]!.hasOwnName {
            let x = files[k]!
            n[x.media]! += 1
            files[k]!.name = (x.date.map { f.string(from: $0) } ?? "\(x.media == .photo ? "Photo" : "Video") \(String(format: "%04d", n[x.media]!))") + "." + x.ext
        }
    }
}
