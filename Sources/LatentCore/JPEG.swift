import Foundation

/// Reads a JPEG the way a viewer would, without keeping the picture. A file that lost a piece,
/// or has a piece of another file in the middle of it, stops making sense here, and the place where
/// it does is known.
enum JPEG {
    static func parse(_ b: Body) throws -> Parsed? {
        var out = Parsed(ext: "jpg", media: .photo, length: 0, condition: .damaged)
        var at: Int64 = 2, frame: Frame?, tables = Tables(), extra: Int64 = 0
        while true {
            let h = try b.read(at, 4)
            guard h.count >= 2, h[0] == 0xFF else { break }
            let m = h[1]
            if m == 0xFF { at += 1; continue }
            if m == 0xD9 {
                at += 2
                guard frame != nil else { return nil }
                out.length = at
                out.condition = .whole
                out.endIsSure = true
                // Some cameras put more pictures after the first and say where they end.
                if extra > at, extra < at + (64 << 20), case let n = try b.read(extra - 2, 2), n == [0xFF, 0xD9] { out.length = extra }
                return out
            }
            let n = h.be16(2)
            guard h.count == 4, n >= 2, (0xC0...0xFE).contains(m), !(0xD0...0xD8).contains(m) else { break }
            let d = try b.read(at + 4, n - 2)
            guard d.count == n - 2 else { break }
            switch m {
            case 0xC4: guard tables.huffman(d) else { return finish(&out, at, frame) }
            case 0xDD: tables.restart = d.be16(0)
            case 0xC0, 0xC1, 0xC2, 0xC3, 0xC9, 0xCA:
                guard let f = Frame(d, m) else { return frame == nil ? nil : finish(&out, at, frame) }
                frame = f
                out.width = f.width
                out.height = f.height
            case 0xE1 where d.has("Exif\0\0"): out.date = try TIFF.info(b, base: at + 10, limit: 1 << 16)?.date
            case 0xE2 where d.has("MPF\0"): extra = Self.extent(d, base: at + 8)
            case 0xDA:
                guard let f = frame else { return nil }
                let end: Int64, ok: Bool
                (end, ok) = try scan(b, at + 4 + Int64(d.count), f, tables, d)
                guard ok else { return finish(&out, end, frame) }
                at = end
                continue
            default: break
            }
            at += Int64(n) + 2
        }
        return frame == nil ? nil : finish(&out, at, frame)
    }

    private static func finish(_ p: inout Parsed, _ at: Int64, _ f: Frame?) -> Parsed? {
        guard f != nil, at > 2048 else { return nil }
        p.length = at
        return p
    }

    /// The multi-picture index: where the last picture in the file ends.
    private static func extent(_ d: [UInt8], base: Int64) -> Int64 {
        let big = d.has("MM", at: 4)
        func u16(_ i: Int) -> Int { big ? d.be16(i) : d.le16(i) }
        func u32(_ i: Int) -> Int { big ? d.be32(i) : d.le32(i) }
        let i = 4 + u32(8)
        guard i + 2 <= d.count else { return 0 }
        var end: Int64 = 0
        for k in 0..<min(u16(i), 32) where u16(i + 2 + k * 12) == 0xB002 {
            let n = u32(i + 6 + k * 12), o = 4 + u32(i + 10 + k * 12)
            for e in stride(from: o, to: min(o + n, d.count - 15), by: 16) where u32(e + 8) > 0 { end = max(end, base + Int64(u32(e + 8)) + Int64(u32(e + 4))) }
        }
        return end
    }

    struct Frame {
        var width, height: Int
        var progressive: Bool
        var checkable: Bool
        var parts: [(id: UInt8, h: Int, v: Int)] = []
        init?(_ d: [UInt8], _ m: UInt8) {
            guard d.count >= 9, [1, 3, 4].contains(d[5]), d.count >= 6 + Int(d[5]) * 3 else { return nil }
            height = d.be16(1)
            width = d.be16(3)
            progressive = m == 0xC2
            checkable = (m == 0xC0 || m == 0xC1) && d[0] == 8 && height > 0
            guard width > 0, [8, 12, 14, 16].contains(d[0]) || m == 0xC3 else { return nil }
            for i in 0..<Int(d[5]) {
                let s = d[7 + i * 3]
                guard (1...4).contains(s >> 4), (1...4).contains(s & 15) else { return nil }
                parts.append((d[6 + i * 3], Int(s >> 4), Int(s & 15)))
            }
        }
    }

    struct Tables {
        var restart = 0
        /// For every 16 bits that can come next: how many belong to the code, and what it means. Zero is no code.
        var codes: [Int: [UInt16]] = [:]
        mutating func huffman(_ d: [UInt8]) -> Bool {
            var i = 0
            while i + 17 <= d.count {
                let id = Int(d[i]), sizes = d[i + 1..<i + 17].map(Int.init), total = sizes.reduce(0, +)
                guard id & 15 < 4, id >> 4 < 2, i + 17 + total <= d.count, total <= 256 else { return false }
                var t = [UInt16](repeating: 0, count: 65536), code = 0, k = i + 17
                for len in 1...16 {
                    for _ in 0..<sizes[len - 1] {
                        let lo = code << (16 - len), hi = lo + 1 << (16 - len)
                        guard hi <= 65536 else { return false }
                        let v = UInt16(len) << 8 | UInt16(d[k])
                        for x in lo..<hi { t[x] = v }
                        code += 1
                        k += 1
                    }
                    code <<= 1
                }
                codes[id] = t
                i = k
            }
            return i == d.count
        }
    }

    /// Goes through the picture data. Returns where the next marker is, or where sense ran out.
    private static func scan(_ b: Body, _ from: Int64, _ f: Frame, _ t: Tables, _ head: [UInt8]) throws -> (Int64, Bool) {
        var s = Stream(b, from)
        let n = Int(head.first ?? 0)
        if f.checkable, n == f.parts.count, head.count >= 1 + n * 2 {
            // Every block must decode, and there must be exactly as many as the picture's size calls for.
            var plan: [(dc: [UInt16], ac: [UInt16], blocks: Int)] = []
            for i in 0..<n {
                let sel = Int(head[2 + i * 2])
                guard let p = f.parts.first(where: { $0.id == head[1 + i * 2] }), let dc = t.codes[sel >> 4], let ac = t.codes[16 | sel & 15] else { return (from, false) }
                plan.append((dc, ac, n == 1 ? 1 : p.h * p.v))
            }
            let hm = n == 1 ? 1 : f.parts.map(\.h).max()!, vm = n == 1 ? 1 : f.parts.map(\.v).max()!
            let units = ((f.width + 8 * hm - 1) / (8 * hm)) * ((f.height + 8 * vm - 1) / (8 * vm))
            var expect: UInt8 = 0
            for u in 0..<units {
                if t.restart > 0, u > 0, u % t.restart == 0 {
                    guard try s.marker() == 0xD0 + expect else { return (s.place, false) }
                    s.pass()
                    expect = (expect + 1) & 7
                }
                for p in plan { for _ in 0..<p.blocks { guard try s.block(p.dc, p.ac) else { return (s.place, false) } } }
            }
            guard let m = try s.marker(), !(0xD0...0xD8).contains(m) else { return (s.place, false) }
            return (s.place, true)
        }
        // Progressive and rarer kinds: check only that the markers make sense.
        while let m = try s.seek() {
            if (0xD0...0xD7).contains(m) { s.pass(); continue }
            return (s.place, [0xD9, 0xDA, 0xC4, 0xDB, 0xDD, 0xFE, 0xDC].contains(m))
        }
        return (s.place, false)
    }

    /// Picture data as bits.
    private struct Stream {
        let body: Body
        private var base: Int64, buf: [UInt8] = [], i = 0
        private var bits: UInt64 = 0, have = 0
        private var hit: UInt8?
        init(_ b: Body, _ at: Int64) { body = b; base = at }
        /// Where reading has got to. After a marker is found, this is the marker.
        var place: Int64 { base + Int64(i) }

        private mutating func more() throws -> Bool {
            if buf.count - i >= 2 { return true }
            base += Int64(i)
            buf = try body.read(base, 1 << 18)
            i = 0
            return buf.count >= 2
        }

        private mutating func fill() throws {
            while have <= 48 {
                if hit == nil, try more() {
                    let c = buf[i]
                    if c == 0xFF {
                        let d = buf[i + 1]
                        if d == 0 { i += 2 } else if d == 0xFF { i += 1; continue } else { hit = d; continue }
                    } else { i += 1 }
                    bits = bits << 8 | UInt64(c)
                } else { bits <<= 8; short += 8 }
                have += 8
            }
        }
        /// Bits made up past the end.
        private var short = 0

        mutating func block(_ dc: [UInt16], _ ac: [UInt16]) throws -> Bool {
            if have < 32 { try fill() }
            var c = dc[Int(bits >> UInt64(have - 16) & 0xFFFF)]
            guard c != 0, c & 255 <= 11 else { return false }
            have -= Int(c >> 8) + Int(c & 255)
            var k = 1
            while k < 64 {
                if have < 32 { try fill() }
                c = ac[Int(bits >> UInt64(have - 16) & 0xFFFF)]
                guard c != 0 else { return false }
                let size = Int(c & 15), run = Int(c >> 4 & 15)
                have -= Int(c >> 8)
                if size == 0 { if run == 15 { k += 16; if k > 64 { return false }; continue }; break }
                k += run + 1
                guard k <= 64, size <= 10 else { return false }
                have -= size
            }
            return have >= short
        }

        /// The marker that must follow the last block, with nothing but padding before it.
        mutating func marker() throws -> UInt8? {
            guard have - short < 8 else { return nil }
            if let h = hit { return h }
            while try more(), buf[i] == 0xFF {
                let d = buf[i + 1]
                if d == 0xFF { i += 1; continue }
                hit = d == 0 ? nil : d
                return hit
            }
            return nil
        }

        /// Skips ahead to the next marker, whatever lies before it.
        mutating func seek() throws -> UInt8? {
            while try more() {
                if buf[i] != 0xFF { i += 1; continue }
                let d = buf[i + 1]
                if d == 0 { i += 2; continue }
                if d == 0xFF { i += 1; continue }
                return d
            }
            return nil
        }

        mutating func pass() { i += 2; hit = nil; have = 0; short = 0; bits = 0 }
    }
}
