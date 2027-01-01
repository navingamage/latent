import Foundation

public enum Media: String, Sendable, Codable { case photo, video }

/// How sure we are that a file came back whole.
public enum Condition: Int, Sendable, Codable, Comparable {
    /// Checked from start to end.
    case whole
    /// The outline is right, but this format gives no way to check every byte.
    case likely
    case damaged
    public static func < (a: Condition, b: Condition) -> Bool { a.rawValue < b.rawValue }
}

/// What the start of a file says it is.
enum Format {
    case jpeg, tiff, raf, png, gif, movie, riff, mts

    /// Judges the first 512 bytes of a cluster. Quick, because it runs on every one.
    static func at(_ d: ArraySlice<UInt8>) -> Format? {
        let i = d.startIndex
        guard d.count >= 512 else { return nil }
        func has(_ s: StaticString, _ o: Int) -> Bool {
            s.withUTF8Buffer { b in for k in 0..<b.count where d[i + o + k] != b[k] { return false }; return true }
        }
        switch d[i] {
        case 0xFF: return d[i + 1] == 0xD8 && d[i + 2] == 0xFF && (0xC0...0xFE).contains(d[i + 3]) && !(0xD0...0xD9).contains(d[i + 3]) ? .jpeg : nil
        case 0x49: // II
            guard d[i + 1] == 0x49 else { break }
            if d[i + 2] == 0x2A && d[i + 3] == 0 || d[i + 2] == 0x55 && d[i + 3] == 0 || has("RO", 2) || has("RS", 2) { return .tiff }
        case 0x4D: // MM
            if d[i + 1] == 0x4D, d[i + 2] == 0, d[i + 3] == 0x2A { return .tiff }
        case 0x46: if has("FUJIFILMCCD-RAW", 0) { return .raf }
        case 0x89: if has("PNG\r\n", 1) { return .png }
        case 0x47: if has("GIF8", 0) { return .gif }
        case 0x52: if has("RIFF", 0), has("AVI ", 8) || has("WEBP", 8) { return .riff }
        default: break
        }
        if has("ftyp", 4), d[i] == 0, d[i + 1] == 0 { return .movie }
        if has("mdat", 4) || has("moov", 4) || has("wide", 4), d[i] == 0 || has("moov", 4) == false { return .movie }
        if d[i + 4] == 0x47, d[i + 196] == 0x47, d[i + 388] == 0x47 { return .mts }
        return nil
    }
}

/// A file worked out from its contents.
struct Parsed {
    var ext: String
    var media: Media
    var length: Int64
    var condition: Condition
    /// The end was found, not guessed, so the search can carry on after it.
    var endIsSure = false
    var date: Date?
    var width = 0, height = 0
}

enum Parser {
    static func parse(_ b: Body, _ f: Format, size: Int64? = nil) throws -> Parsed? {
        switch f {
        case .jpeg: return try JPEG.parse(b)
        case .tiff: return try TIFF.parse(b, size: size)
        case .raf: return try raf(b)
        case .png: return try png(b)
        case .gif: return try gif(b)
        case .movie: return try Movie.parse(b)
        case .riff: return try riff(b)
        case .mts: return try mts(b, size: size)
        }
    }

    private static func raf(_ b: Body) throws -> Parsed? {
        let h = try b.read(0, 148)
        guard h.count == 148 else { return nil }
        let end = [84, 92, 100].map { Int64(h.be32($0)) + Int64(h.be32($0 + 4)) }.max()!
        guard end > 4096, end < 1 << 30 else { return nil }
        let have = b.reach(end), at = Int64(h.be32(84)), n = h.be32(88)
        // The full preview inside can be checked, and lies before the raw picture.
        let preview = n > 0 ? try JPEG.parse(Slice.body(b, at, Int64(n))) : nil
        return Parsed(ext: "raf", media: .photo, length: have, condition: have < end || preview?.condition == .damaged ? .damaged : .likely, date: preview?.date, width: preview?.width ?? 0, height: preview?.height ?? 0)
    }

    private static func png(_ b: Body) throws -> Parsed? {
        var at: Int64 = 8, w = 0, h = 0
        while true {
            let c = try b.read(at, 24)
            guard c.count >= 12, c[4..<8].allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }), c.be32(0) >= 0 else { break }
            if at == 8 { guard c.has("IHDR", at: 4) else { return nil }; w = c.be32(8); h = c.be32(12) }
            let n = c.be32(0), d = try b.read(at + 4, n + 8)
            guard d.count == n + 8, crc(d[0..<n + 4]) == UInt32(d.be32(n + 4)) else { break }
            at += Int64(n) + 12
            if c.has("IEND", at: 4) { return Parsed(ext: "png", media: .photo, length: at, condition: .whole, endIsSure: true, width: w, height: h) }
        }
        return at > 4096 ? Parsed(ext: "png", media: .photo, length: at, condition: .damaged, width: w, height: h) : nil
    }

    private static let table: [UInt32] = (0..<256).map { var c = UInt32($0); for _ in 0..<8 { c = c & 1 == 1 ? 0xEDB8_8320 ^ c >> 1 : c >> 1 }; return c }
    static func crc(_ d: ArraySlice<UInt8>) -> UInt32 { ~d.reduce(~UInt32(0)) { table[Int(UInt8(truncatingIfNeeded: $0) ^ $1)] ^ $0 >> 8 } }

    private static func gif(_ b: Body) throws -> Parsed? {
        let h = try b.read(0, 13)
        guard h.count == 13, h.has("7a", at: 4) || h.has("9a", at: 4) else { return nil }
        var at: Int64 = 13 + (h[10] & 0x80 != 0 ? 3 << Int64(h[10] & 7 + 1) : 0)
        func skip() throws -> Bool { while true { guard let n = try b.read(at, 1).first else { return false }; at += Int64(n) + 1; if n == 0 { return true } } }
        func done(_ c: Condition) -> Parsed { Parsed(ext: "gif", media: .photo, length: b.reach(at), condition: c, endIsSure: c == .whole, width: h.le16(6), height: h.le16(8)) }
        while let t = try b.read(at, 1).first {
            switch t {
            case 0x3B: at += 1; return done(.whole)
            case 0x21: at += 2; guard try skip() else { return done(.damaged) }
            case 0x2C:
                let d = try b.read(at, 10)
                guard d.count == 10 else { return done(.damaged) }
                at += 11 + (d[9] & 0x80 != 0 ? 3 << Int64(d[9] & 7 + 1) : 0)
                guard try skip() else { return done(.damaged) }
            default: return at > 2048 ? done(.damaged) : nil
            }
        }
        return nil
    }

    private static func riff(_ b: Body) throws -> Parsed? {
        let h = try b.read(0, 64), avi = h.has("AVI ", at: 8)
        var end = Int64(h.le32(4)) + 8
        guard end > 1024 else { return nil }
        // Long recordings carry on in further parts.
        while avi, case let n = try b.read(end, 12), n.has("RIFF"), n.has("AVIX", at: 8) { end += Int64(n.le32(4)) + 8 }
        let have = b.reach(end), sure = have == end
        return Parsed(ext: avi ? "avi" : "webp", media: avi ? .video : .photo, length: have, condition: sure ? .likely : .damaged)
    }

    /// AVCHD: packets of 192 bytes, each with the same mark. It has no overall length, so it ends where the marks do.
    private static func mts(_ b: Body, size: Int64?) throws -> Parsed? {
        var at: Int64 = 0
        outer: while size == nil || at < size! {
            let d = try b.read(at, 192 * 4096)
            guard d.count >= 192 else { break }
            for i in stride(from: 0, to: d.count / 192 * 192, by: 192) { guard d[i + 4] == 0x47 else { at += Int64(i); break outer } }
            at += Int64(d.count / 192 * 192)
        }
        guard at > 192 * 512 else { return nil }
        return Parsed(ext: "mts", media: .video, length: min(at, size ?? .max), condition: size.map { at < $0 / 192 * 192 } ?? false ? .damaged : .likely)
    }
}

/// Part of a file, read as if it were a file.
enum Slice {
    static func body(_ b: Body, _ at: Int64, _ n: Int64) -> Body {
        let all = b.runs(at + n)
        var skip = at, out: [Run] = []
        for r in all {
            if skip >= r.count { skip -= r.count; continue }
            out.append(Run(at: r.at + skip, count: r.count - skip))
            skip = 0
        }
        return Body(b.reader, out)
    }
}

// MARK: TIFF, which is also what most raw photos are

enum TIFF {
    struct Info {
        var end: Int64 = 0
        var make = "", model = ""
        var date: Date?
        var dng = false
        var width = 0, height = 0
        var previews: [(Int64, Int64)] = []
        var openEnded = false
    }

    static func parse(_ b: Body, size: Int64?) throws -> Parsed? {
        let h = try b.read(0, 16)
        guard h.count == 16, let i = try info(b, base: 0), i.end > 1024 else { return nil }
        let make = i.make.uppercased()
        let ext = h.has("IIU") ? "rw2" : h.has("IIR") || make.hasPrefix("OLYMPUS") || make.hasPrefix("OM DIGITAL") ? "orf" : h.has("CR", at: 8) ? "cr2" : i.dng ? "dng"
            : make.hasPrefix("NIKON") ? "nef" : make.hasPrefix("SONY") ? "arw" : make.hasPrefix("PENTAX") || make.hasPrefix("RICOH") ? "pef" : make.hasPrefix("SAMSUNG") ? "srw" : "tif"
        let end = size ?? i.end, have = b.reach(end)
        var bad = have < end || i.end > max(end, have)
        // Raw data cannot be checked, but the camera's own full-size preview beside it can.
        var best: Parsed?
        for (at, n) in i.previews where n > 4096 { if let p = try JPEG.parse(Slice.body(b, at, n)), p.width * p.height > (best?.width ?? 0) * (best?.height ?? 0) { best = p; if p.condition == .damaged { bad = true } } else if n > 100_000 { bad = true } }
        return Parsed(ext: ext, media: .photo, length: have, condition: bad ? .damaged : .likely, date: i.date, width: max(i.width, best?.width ?? 0), height: max(i.height, best?.height ?? 0))
    }

    /// Walks every list of fields, keeping the furthest byte that anything points at.
    static func info(_ b: Body, base: Int64, limit: Int64 = 1 << 31) throws -> Info? {
        let h = try b.read(base, 8)
        guard h.count == 8 else { return nil }
        let big = h[0] == 0x4D
        func u16(_ d: [UInt8], _ i: Int) -> Int { big ? d.be16(i) : d.le16(i) }
        func u32(_ d: [UInt8], _ i: Int) -> Int { big ? d.be32(i) : d.le32(i) }
        var out = Info(), queue = [Int64(u32(h, 4))], seen: Set<Int64> = []
        while let at = queue.popLast() {
            guard at >= 8, at < limit, seen.count < 64, seen.insert(at).inserted else { continue }
            let c = try b.read(base + at, 2), n = u16(c, 0)
            guard c.count == 2, n > 0, n < 1000 else { if seen.count == 1 { return nil }; continue }
            let d = try b.read(base + at + 2, n * 12 + 4)
            guard d.count == n * 12 + 4 else { return seen.count == 1 ? nil : out }
            out.end = max(out.end, at + 2 + Int64(d.count))
            var offsets: [Int] = [], counts: [Int] = [], jpeg = 0, jpegSize = 0, compression = 0, w = 0, t = 0
            for i in 0..<n {
                let o = i * 12, tag = u16(d, o), type = u16(d, o + 2), count = u32(d, o + 4)
                guard (1...13).contains(type) else { if seen.count == 1, i == 0 { return nil }; continue }
                let unit = [0, 1, 1, 2, 4, 8, 1, 1, 2, 4, 8, 4, 8, 4][type], bytes = count * unit
                let away = bytes > 4, v = u32(d, o + 8)
                if away { if v + bytes < limit { out.end = max(out.end, Int64(v + bytes)) } else { continue } }
                func list(_ most: Int = 100_000) throws -> [Int] {
                    guard unit == 2 || unit == 4, count <= most else { return [] }
                    let s = away ? try b.read(base + Int64(v), bytes) : Array(d[o + 8..<o + 12])
                    return (0..<count).compactMap { $0 * unit + unit <= s.count ? (unit == 2 ? u16(s, $0 * 2) : u32(s, $0 * 4)) : nil }
                }
                func text() throws -> String { (away ? try b.read(base + Int64(v), min(bytes, 128)) : Array(d[o + 8..<o + 8 + min(bytes, 4)])).prefix { $0 != 0 }.map { String(UnicodeScalar($0)) }.joined().trimmingCharacters(in: .whitespaces) }
                switch tag {
                case 0x100: w = try list().first ?? 0
                case 0x101: t = try list().first ?? 0
                case 0x103: compression = try list().first ?? 0
                case 0x10F: out.make = try text()
                case 0x110: out.model = try text()
                case 0x111, 0x144: offsets += try list()
                case 0x117, 0x145: counts += try list()
                case 0x118 where h.has("IIU"): offsets = try list()
                case 0x201: jpeg = v
                case 0x202: jpegSize = v
                case 0x14A, 0x8769, 0x8825, 0xA005: queue += try list(16).map(Int64.init)
                case 0x9003: out.date = Self.date(try text()) ?? out.date
                case 0x132: if out.date == nil { out.date = Self.date(try text()) }
                case 0xC612: out.dng = true
                case 0x2E where h.has("IIU"): out.previews.append((Int64(v), Int64(count)))
                default: break
                }
            }
            if offsets.count == counts.count {
                for (o, c) in zip(offsets, counts) where o + c < limit { out.end = max(out.end, Int64(o + c)) }
                if offsets.count == 1, [6, 7, 99].contains(compression), seen.count > 1 || offsets[0] > 0 { if compression == 6 { out.previews.append((Int64(offsets[0]), Int64(counts[0]))) } }
            } else if let o = offsets.max() { out.end = max(out.end, Int64(o)); out.openEnded = true }
            if jpeg > 0, jpegSize > 0, jpeg + jpegSize < limit { out.end = max(out.end, Int64(jpeg + jpegSize)); out.previews.append((Int64(jpeg), Int64(jpegSize))) }
            if w * t > out.width * out.height { out.width = w; out.height = t }
            let more = u32(d, n * 12)
            if more > 0 { queue.append(Int64(more)) }
        }
        return out
    }

    /// "2026:08:14 15:32:10". Cameras do not say which time zone they mean, so it is taken as local.
    static func date(_ s: String) -> Date? {
        let p = s.split(whereSeparator: { ": -T".contains($0) }).compactMap { Int($0) }
        guard p.count >= 6, (1980...2100).contains(p[0]), (1...12).contains(p[1]), (1...31).contains(p[2]), p[3] < 24, p[4] < 60 else { return nil }
        return Calendar(identifier: .gregorian).date(from: DateComponents(year: p[0], month: p[1], day: p[2], hour: p[3], minute: p[4], second: p[5]))
    }
}

// MARK: MP4, MOV, HEIC and Canon CR3, which share one structure

enum Movie {
    private static let known: Set<String> = ["ftyp", "moov", "mdat", "free", "skip", "wide", "uuid", "meta", "moof", "mfra", "mfro", "sidx", "ssix", "styp", "pnot", "udta", "PICT", "emsg", "prft", "idat", "thma", "sefd", "mpvd", "beam", "inst", "camm", "bloc", "pdin"]

    static func parse(_ b: Body) throws -> Parsed? {
        var at: Int64 = 0, brand = "", seen: [String] = [], moov: Run?, short = false, mdatEnd: Int64 = 0
        while true {
            let h = try b.read(at, 16)
            guard h.count >= 8 else { break }
            let type = h.ascii(4, 4)
            guard known.contains(type) else { break }
            var n = Int64(h.be32(0))
            if n == 1 { n = h.be64(8) }
            if n == 0 || n < 8 || n > 1 << 40 { if n == 0, type == "mdat" { short = true; at = b.reach(at + (1 << 32)) }; break }
            if type == "ftyp" { if at > 0 { break }; guard n < 512 else { return nil }; brand = h.ascii(8, 4) }
            if type == "moov" { if moov != nil { break }; guard n < 512 << 20 else { break }; moov = Run(at: at, count: n) }
            seen.append(type)
            let end = at + n
            if b.reach(end) < end { short = true; at = b.reach(end); break }
            at = end
            if type == "mdat" { mdatEnd = end }
        }
        guard at > 1024, seen.contains("ftyp") || seen.contains("moov") || (seen.contains("mdat") && at > 1 << 20) else { return nil }
        let photo = ["heic", "heix", "heim", "heis", "mif1", "msf1", "avif", "crx "].contains(brand)
        if photo {
            let ext = brand == "crx " ? "cr3" : brand == "avif" ? "avif" : "heic"
            let core = ext == "cr3" ? moov != nil : seen.contains("meta")
            var w = 0, h = 0, date: Date?
            if ext == "heic", let d = try? exif(b, at) { date = d }
            if ext == "cr3", let m = moov, let i = try canon(b, m) { date = i.date; w = i.width; h = i.height }
            return Parsed(ext: ext, media: .photo, length: at, condition: short || !core || !seen.contains("mdat") ? .damaged : .likely, endIsSure: core && !short, date: date, width: w, height: h)
        }
        let ext = brand == "qt  " || brand.isEmpty ? "mov" : "mp4"
        guard let m = moov else { return Parsed(ext: ext, media: .video, length: at, condition: seen.contains("moof") && !short ? .likely : .damaged) }
        let t = try track(b, m)
        let bad = short || (t.last > at) || (!seen.contains("mdat") && !seen.contains("moof"))
        // An index sitting right where the recording ends shows that the stretch before it is all there.
        return Parsed(ext: ext, media: .video, length: at, condition: bad ? .damaged : .likely, endIsSure: !bad && m.at >= mdatEnd, date: t.date, width: t.width, height: t.height)
    }

    /// The recording's date and size, and the furthest place its index points at.
    private static func track(_ b: Body, _ m: Run) throws -> (date: Date?, last: Int64, width: Int, height: Int) {
        var out: (date: Date?, last: Int64, width: Int, height: Int) = (nil, 0, 0, 0)
        func walk(_ from: Int64, _ to: Int64, _ depth: Int) throws {
            var at = from
            while at + 8 <= to {
                let h = try b.read(at, 16), type = h.ascii(4, 4)
                var n = Int64(h.be32(0)), head: Int64 = 8
                if n == 1 { n = h.be64(8); head = 16 }
                guard h.count == 16, n >= 8, at + n <= to else { return }
                switch type {
                case "trak", "mdia", "minf", "stbl": if depth < 6 { try walk(at + head, at + n, depth + 1) }
                case "mvhd":
                    let d = try b.read(at + 8, 24), t = d.first == 1 ? d.be64(4) : Int64(d.be32(4))
                    if t > 2_082_844_800, t < 2_082_844_800 + 4_102_444_800 { out.date = Date(timeIntervalSince1970: Double(t - 2_082_844_800)) }
                case "tkhd":
                    let d = try b.read(at + n - 8, 8), w = d.be32(0) >> 16, h = d.be32(4) >> 16
                    if w * h > out.width * out.height { out.width = w; out.height = h }
                case "stco": let c = try b.read(at + 12, 4).be32(0); if c > 0, Int64(c) * 4 + 16 <= n { out.last = max(out.last, Int64(try b.read(at + 12 + Int64(c) * 4, 4).be32(0))) }
                case "co64": let c = try b.read(at + 12, 4).be32(0); if c > 0, Int64(c) * 8 + 16 <= n { out.last = max(out.last, try b.read(at + 8 + Int64(c) * 8, 8).be64(0)) }
                default: break
                }
                at += n
            }
        }
        try walk(m.at + 8, m.end, 0)
        return out
    }

    /// Canon keeps the camera's own notes in small TIFFs inside the index.
    private static func canon(_ b: Body, _ m: Run) throws -> TIFF.Info? {
        let d = try b.read(m.at, Int(min(m.count, 1 << 18)))
        var out: TIFF.Info?
        for name in ["CMT1", "CMT2"] {
            guard let i = find(name, d), let t = try TIFF.info(b, base: m.at + Int64(i) + 4, limit: 1 << 20) else { continue }
            if var o = out { o.date = t.date ?? o.date; out = o } else { out = t }
        }
        return out
    }

    private static func exif(_ b: Body, _ n: Int64) throws -> Date? {
        let d = try b.read(0, Int(min(n, 1 << 18)))
        for s in ["Exif\0\0II*\0", "Exif\0\0MM\0*"] { if let i = find(s, d) { return try TIFF.info(b, base: Int64(i) + 6, limit: 1 << 20)?.date } }
        return nil
    }

    private static func find(_ s: String, _ d: [UInt8]) -> Int? { Data(d).range(of: Data(s.utf8))?.lowerBound }
}
