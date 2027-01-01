import Foundation

/// One file or folder as a card's own folder list describes it.
struct Entry {
    var name: String
    var isFolder: Bool
    var size: Int64
    var cluster: Int
    var deleted: Bool
    /// exFAT marks files that lie in one piece and keeps no chain for them.
    var onePiece = false
    var date: Date?
}

/// A FAT or exFAT volume, the formats cameras use.
final class Volume {
    enum Kind: String { case fat12 = "FAT12", fat16 = "FAT16", fat32 = "FAT32", exfat = "exFAT" }
    let kind: Kind
    let start: Int64
    let length: Int64
    let clusterSize: Int
    let clusters: Int
    let dataStart: Int64
    let root: Int
    private let rootRegion: Run?
    private(set) var fat: [UInt32] = []
    /// Clusters that hold files still on the card. Anything else may hold lost ones.
    var used: Bits
    private let reader: Reader

    var dataEnd: Int64 { dataStart + Int64(clusters) * Int64(clusterSize) }
    func offset(_ c: Int) -> Int64 { dataStart + Int64(c - 2) * Int64(clusterSize) }
    func cluster(_ at: Int64) -> Int? { at >= dataStart && at < dataEnd ? Int((at - dataStart) / Int64(clusterSize)) + 2 : nil }
    func valid(_ c: Int) -> Bool { c >= 2 && c < clusters + 2 }

    /// Every volume on the card: from the partition table, or filling the card with no table at all.
    static func find(_ r: Reader) throws -> [Volume] {
        var starts: [Int64] = [0]
        let m = try r.read(0, 512)
        if m.count == 512, m.le16(510) == 0xAA55 {
            for i in 0..<4 {
                let e = 446 + i * 16, type = m[e + 4], lba = m.le32(e + 8)
                if type == 0xEE {
                    let h = try r.read(512, 512)
                    if h.has("EFI PART") {
                        let t = try r.read(h.le64(72) &* 512, min(128, h.le32(80)) * 128)
                        for k in stride(from: 0, to: t.count - 127, by: 128) where t[k..<k + 16].contains(where: { $0 != 0 }) { starts.append(t.le64(k + 32) &* 512) }
                    }
                } else if type != 0, lba > 0 { starts.append(Int64(lba) * 512) }
            }
        }
        // A wiped partition table: cameras almost always start the volume at one of these places.
        starts += [63, 128, 135, 137, 2048, 8192, 16384, 32768, 65536].map { $0 * 512 }
        var out: [Volume] = []
        for s in starts where s >= 0 && s < r.source.size && !out.contains(where: { s >= $0.start && s < $0.start + $0.length }) {
            // Both formats keep a spare copy of the first sector.
            for spare in [0, 6, 12] as [Int64] {
                if let v = try Volume(r, at: s, boot: r.read(s + spare * 512, 512)) { out.append(v); break }
            }
        }
        return out
    }

    private init?(_ r: Reader, at s: Int64, boot b: [UInt8]) throws {
        guard b.count == 512, b.le16(510) == 0xAA55 else { return nil }
        reader = r
        start = s
        if b.has("EXFAT   ", at: 3) {
            let ss = Int(b[108]), cs = Int(b[109])
            guard (9...12).contains(ss), ss + cs <= 25 else { return nil }
            let sector = 1 << ss
            kind = .exfat
            clusterSize = sector << cs
            length = b.le64(72) &* Int64(sector)
            dataStart = s + Int64(b.le32(88)) * Int64(sector)
            root = b.le32(96)
            rootRegion = nil
            let n = b.le32(92)
            guard n > 0, n < 1 << 28, length > 0, dataStart < r.source.size else { return nil }
            clusters = n
            used = Bits(n + 2)
            let f = try r.read(s + Int64(b.le32(80)) * Int64(sector), (n + 2) * 4)
            fat = Self.words(f)
        } else {
            let sector = b.le16(11), per = Int(b[13]), reserved = b.le16(14), copies = Int(b[16]), rootEntries = b.le16(17)
            guard [512, 1024, 2048, 4096].contains(sector), per > 0, per & (per - 1) == 0, reserved > 0, (1...2).contains(copies), b[0] == 0xEB || b[0] == 0xE9 else { return nil }
            let total = b.le16(19) != 0 ? b.le16(19) : b.le32(32), fatSize = b.le16(22) != 0 ? b.le16(22) : b.le32(36)
            let rootSectors = (rootEntries * 32 + sector - 1) / sector, head = reserved + copies * fatSize + rootSectors
            guard fatSize > 0, total > head else { return nil }
            let n = min((total - head) / per, fatSize * sector / (b.le16(22) != 0 ? 1 : 4))
            kind = b.le16(22) == 0 ? .fat32 : n < 4085 ? .fat12 : .fat16
            clusterSize = sector * per
            length = Int64(total) * Int64(sector)
            dataStart = s + Int64(head) * Int64(sector)
            clusters = n
            used = Bits(n + 2)
            root = kind == .fat32 ? b.le32(44) : 0
            let fatAt = s + Int64(reserved) * Int64(sector)
            rootRegion = kind == .fat32 ? nil : Run(at: fatAt + Int64(copies * fatSize * sector), count: Int64(rootEntries * 32))
            switch kind {
            case .fat32: fat = Self.words(try r.read(fatAt, (n + 2) * 4)).map { $0 & 0x0FFF_FFFF }
            case .fat16: let f = try r.read(fatAt, (n + 2) * 2); fat = (0..<f.count / 2).map { let v = UInt32(f.le16($0 * 2)); return v >= 0xFFF7 ? v | 0x0FFF_0000 : v }
            default: let f = try r.read(fatAt, (n + 2) * 3 / 2 + 2); fat = (0..<n + 2).map { let v = UInt32(f.le16($0 * 3 / 2) >> ($0 % 2 * 4) & 0xFFF); return v >= 0xFF7 ? v | 0x0FFF_F000 : v }
            }
        }
    }

    private static func words(_ f: [UInt8]) -> [UInt32] {
        f.withUnsafeBytes { p in (0..<f.count / 4).map { UInt32(littleEndian: p.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) } }
    }

    // MARK: Following a file

    private func link(_ c: Int) -> Int? {
        guard c < fat.count else { return nil }
        let n = Int(fat[c])
        return valid(n) ? n : nil
    }
    private func run(_ c: Int) -> Run { Run(at: offset(c), count: Int64(clusterSize)) }

    /// The clusters a file names, one after another, as long as the chain holds.
    func chain(from c: Int, limit: Int64 = .max) -> Body {
        var at: Int? = valid(c) ? c : nil, left = clusters
        return Body(reader, limit: limit) { [self] in
            guard let k = at, left > 0 else { return nil }
            left -= 1
            at = link(k)
            return run(k)
        }
    }

    /// From here on, stepping over files that are still on the card. Erasing a file forgets its chain,
    /// and a camera fills free clusters in order, so this is how an erased file usually lies.
    func free(from c: Int, limit: Int64 = .max) -> Body {
        var k = c
        return Body(reader, limit: limit) { [self] in
            while valid(k), used[k] { k += 1 }
            guard valid(k) else { return nil }
            defer { k += 1 }
            return run(k)
        }
    }

    func straight(from c: Int, limit: Int64) -> Body { Body(reader, limit: limit, next: { var k = c; return { [self] in defer { k += 1 }; return valid(k) ? run(k) : nil } }()) }

    /// Whether the card still has a chain for this cluster that says more than "the next one".
    func hasChain(_ c: Int) -> Bool { link(c) != nil }

    /// Marks a file that is still there, so that nothing looks for lost ones inside it.
    func claim(_ e: Entry) {
        guard valid(e.cluster) else { return }
        let n = Int((max(e.size, 1) + Int64(clusterSize) - 1) / Int64(clusterSize))
        if e.onePiece { for c in e.cluster..<min(e.cluster + n, clusters + 2) { used[c] = true }; return }
        var c: Int? = e.cluster, left = e.isFolder ? clusters : n
        while let k = c, left > 0, !used[k] { used[k] = true; left -= 1; c = link(k) }
    }

    // MARK: Folders

    func rootEntries() throws -> [Entry] {
        if let r = rootRegion { return entries(try reader.read(r.at, Int(r.count))) }
        claim(Entry(name: "", isFolder: true, size: 0, cluster: root, deleted: false))
        return entries(try chain(from: root).read(0, 64 << 20))
    }

    func entries(in e: Entry) throws -> [Entry] {
        guard valid(e.cluster) else { return [] }
        let most = e.size > 0 ? Int(min(e.size, 64 << 20)) : 64 << 20
        if e.onePiece { return entries(try straight(from: e.cluster, limit: Int64(most)).read(0, most)) }
        // An erased folder has lost its chain. Read its first cluster, and let the sweep find the rest.
        if e.deleted { return entries(try reader.read(offset(e.cluster), clusterSize), all: true) }
        return entries(try chain(from: e.cluster).read(0, most))
    }

    /// Reads a folder's list, erased entries included. `all` reads on past the end mark, for a list found loose on the card.
    func entries(_ d: [UInt8], all: Bool = false) -> [Entry] { kind == .exfat ? exfat(d) : Self.fat(d) }

    static func fat(_ d: [UInt8]) -> [Entry] {
        var out: [Entry] = [], long: [(sum: UInt8, text: [UInt16])] = []
        for i in stride(from: 0, to: d.count - 31, by: 32) {
            if d[i] == 0 { break }
            let attr = d[i + 11], gone = d[i] == 0xE5
            if attr == 0x0F {
                var t: [UInt16] = []
                for o in [1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30] { let u = UInt16(d.le16(i + o)); if u == 0 || u == 0xFFFF { break }; t.append(u) }
                if let l = long.last, l.sum != d[i + 13] { long = [] }
                long.append((d[i + 13], t))
                continue
            }
            defer { long = [] }
            if attr & 0x08 != 0 || d[i] == 0x2E || attr & 0xC0 != 0 { continue }
            var raw = Array(d[i..<i + 11])
            if raw[0] == 0x05 { raw[0] = 0xE5 }
            guard raw.dropFirst().allSatisfy({ $0 >= 0x20 && $0 != 0x7F }) else { continue }
            func text(_ r: Range<Int>, _ lower: Bool) -> String {
                let s = String(raw[r].map { $0 < 128 ? Character(UnicodeScalar($0)) : "_" }).trimmingCharacters(in: .whitespaces)
                return lower ? s.lowercased() : s
            }
            if gone { raw[0] = 0x3F }
            let ext = text(8..<11, d[i + 12] & 0x10 != 0)
            var name = text(0..<8, d[i + 12] & 0x08 != 0) + (ext.isEmpty ? "" : "." + ext)
            if gone { name = firstLetter(name) }
            let sum = Array(d[i..<i + 11]).reduce(UInt8(0)) { ($0 >> 1 | $0 << 7) &+ $1 }
            if let l = long.first, gone || l.sum == sum {
                let s = String(decoding: long.reversed().flatMap(\.text), as: UTF16.self)
                if !s.isEmpty { name = s }
            }
            out.append(Entry(name: name, isFolder: attr & 0x10 != 0, size: Int64(d.le32(i + 28)), cluster: d.le16(i + 20) << 16 | d.le16(i + 26), deleted: gone, date: dosDate(d.le16(i + 24), d.le16(i + 22))))
        }
        return out
    }

    /// Erasing a file on FAT overwrites the first letter of its name. Cameras use few enough names to put most back.
    static func firstLetter(_ n: String) -> String {
        let rest = n.dropFirst().uppercased()
        if rest.range(of: "^\\d\\d[A-Z_]", options: .regularExpression) != nil { return "1" + n.dropFirst() } // 100CANON
        if rest.range(of: "^\\d{4}\\.", options: .regularExpression) != nil { return "C" + n.dropFirst() } // C0001.MP4
        for (s, c) in [("MG_", "I"), ("SC", "D"), ("OPR", "G"), ("X0", "G"), ("H0", "G"), ("L0", "G"), ("VI_", "M"), ("VID", "M"), ("JI_", "D"), ("ICT", "P"), ("IMG", "_"), ("DSC", "_"), ("10", "P"), ("CIM", "D")] where rest.hasPrefix(s) { return c + n.dropFirst() }
        return "_" + n.dropFirst()
    }

    private static func dosDate(_ d: Int, _ t: Int) -> Date? {
        guard d != 0, (1...12).contains(d >> 5 & 15), (1...31).contains(d & 31) else { return nil }
        return Calendar(identifier: .gregorian).date(from: DateComponents(year: 1980 + d >> 9, month: d >> 5 & 15, day: d & 31, hour: t >> 11, minute: t >> 5 & 63, second: (t & 31) * 2))
    }

    private func exfat(_ d: [UInt8]) -> [Entry] {
        var out: [Entry] = [], i = 0
        while i + 32 <= d.count {
            guard d[i] & 0x7F == 0x05, let (e, n) = exfatSet(d, i) else { i += 32; continue }
            out.append(e)
            i += n
        }
        return out
    }

    private func exfatSet(_ d: [UInt8], _ i: Int) -> (Entry, Int)? {
        let more = Int(d[i + 1]), n = (more + 1) * 32
        guard (2...18).contains(more), i + n <= d.count, d[i + 32] & 0x7F == 0x40 else { return nil }
        // Erasing only clears the top bit of each part, so the checksum still proves that they belong together.
        var sum: UInt16 = 0
        for k in 0..<n where k != 2 && k != 3 { sum = (sum >> 1 | sum << 15) &+ UInt16(k % 32 == 0 ? d[i + k] | 0x80 : d[i + k]) }
        guard Int(sum) == d.le16(i + 2) else { return nil }
        let s = i + 32, chars = Int(d[s + 3])
        var u: [UInt16] = []
        for k in 2...more where d[i + k * 32] & 0x7F == 0x41 { for o in 0..<15 { u.append(UInt16(d.le16(i + k * 32 + 2 + o * 2))) } }
        guard chars > 0, u.count >= chars else { return nil }
        let t = d.le32(i + 12)
        return (Entry(name: String(decoding: u.prefix(chars), as: UTF16.self), isFolder: d[i + 4] & 0x10 != 0, size: d.le64(s + 24), cluster: d.le32(s + 20), deleted: d[i] & 0x80 == 0, onePiece: d[s + 1] & 2 != 0, date: Self.dosDate(t >> 16, t & 0xFFFF)), n)
    }

    /// Whether a loose cluster looks like part of a folder. Formatting a card forgets the folders but seldom wipes them.
    func looksLikeFolder(_ d: ArraySlice<UInt8>) -> Bool {
        let i = d.startIndex
        guard d.count >= 512 else { return false }
        if kind == .exfat {
            guard [0x85, 0x05, 0xC0, 0x40, 0xC1, 0x41].contains(d[i]) else { return false }
            return !exfat(Array(d.prefix(2048))).isEmpty
        }
        if d[i] == 0x2E { return d[i + 1] == 0x20 && d[i + 11] & 0x10 != 0 && d[i + 32] == 0x2E && d[i + 33] == 0x2E }
        var n = 0
        for k in stride(from: i, to: i + 512, by: 32) {
            if d[k] == 0 { break }
            let a = d[k + 11]
            if a == 0x0F { continue }
            guard a & 0xC0 == 0, d[(k + 1)..<(k + 11)].allSatisfy({ $0 >= 0x20 && $0 < 0x7F }), d[k + 12] & 0xE7 == 0 else { return false }
            n += 1
        }
        return n > 0
    }
}
