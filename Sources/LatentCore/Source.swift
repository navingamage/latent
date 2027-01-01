import Darwin
import Foundation

public enum RecoveryError: LocalizedError, Equatable {
    case cannotOpen(String), cardGone, cancelled, sameCard, noSpace(needed: Int64, free: Int64), cannotSave(String)
    public var errorDescription: String? {
        switch self {
        case .cannotOpen(let why): return "The card could not be read. \(why)"
        case .cardGone: return "The card was removed or stopped answering. Put it back in and scan again."
        case .cancelled: return "Stopped."
        case .sameCard: return "That folder is on the card you are recovering from. Saving there could destroy the photos you want back. Choose a folder on your Mac or another drive."
        case .noSpace(let n, let f):
            let b = ByteCountFormatter()
            return "There is not enough room. You need \(b.string(fromByteCount: n)) and \(b.string(fromByteCount: f)) is free."
        case .cannotSave(let why): return "A file could not be saved. \(why)"
        }
    }
}

/// A card, or a copy of one in a file. It is opened for reading and nothing here can write to it.
public final class CardSource: @unchecked Sendable {
    private let fd: Int32
    public let size: Int64
    let block: Int
    private let lock = NSLock()
    private var bad: [Run] = []
    /// Places that refuse to read, for tests. Set before the first read.
    var faults: [Run] = []

    /// Takes over an open descriptor, which must be read-only.
    public init(descriptor: Int32) throws {
        fd = descriptor
        guard fcntl(fd, F_GETFL) & O_ACCMODE == O_RDONLY else { close(descriptor); throw RecoveryError.cannotOpen("It was not opened read-only.") }
        var st = stat()
        guard fstat(fd, &st) == 0 else { close(descriptor); throw RecoveryError.cannotOpen(String(cString: strerror(errno))) }
        let type = st.st_mode & S_IFMT
        if type == S_IFCHR || type == S_IFBLK {
            // DKIOCGETBLOCKSIZE and DKIOCGETBLOCKCOUNT, which Swift cannot import.
            var b: UInt32 = 0, n: UInt64 = 0
            guard ioctl(fd, 0x4004_6418, &b) == 0, ioctl(fd, 0x4008_6419, &n) == 0, b > 0 else { close(descriptor); throw RecoveryError.cannotOpen("Its size is unknown.") }
            block = Int(b)
            size = Int64(n) * Int64(b)
        } else {
            block = 1
            size = Int64(st.st_size)
        }
    }

    public convenience init(path: String) throws {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { throw RecoveryError.cannotOpen(String(cString: strerror(errno))) }
        try self.init(descriptor: fd)
    }

    deinit { close(fd) }

    /// Parts of the card that would not read. They come back as zeros.
    public var unreadable: [Run] { lock.withLock { bad } }

    /// True when part of a file would not read, which leaves a hole in it.
    public func hasHoles(_ f: Found) -> Bool { let b = unreadable; return !b.isEmpty && f.runs.contains { r in b.contains { $0.overlaps(r) } } }

    /// Reads up to `count` bytes, fewer at the end of the card.
    func read(_ at: Int64, _ count: Int) throws -> [UInt8] {
        let n = Int(min(Int64(count), size - at))
        guard at >= 0, n > 0 else { return [] }
        // A raw device only reads whole blocks.
        let from = at / Int64(block) * Int64(block)
        let to = min(size, (at + Int64(n) + Int64(block) - 1) / Int64(block) * Int64(block))
        var buf = [UInt8](repeating: 0, count: Int(to - from))
        try fill(&buf, 0, from, buf.count)
        if from == at, buf.count == n { return buf }
        return Array(buf[Int(at - from)..<Int(at - from) + n])
    }

    private func fill(_ buf: inout [UInt8], _ i: Int, _ at: Int64, _ n: Int) throws {
        var done = 0
        while done < n {
            let want = Run(at: at + Int64(done), count: Int64(n - done)), broken = faults.contains { $0.overlaps(want) }
            let r = broken ? -1 : buf.withUnsafeMutableBytes { pread(fd, $0.baseAddress! + i + done, n - done, want.at) }
            if broken { errno = EIO }
            if r > 0 { done += r; continue }
            // Nothing is asked for past the end, so an early end means the card or its copy is gone.
            if r == 0 { throw RecoveryError.cardGone }
            if r < 0, errno == EINTR { continue }
            if r < 0, errno == ENXIO || errno == ENODEV || errno == EBADF { throw RecoveryError.cardGone }
            // A bad patch. Read around it in smaller pieces and leave zeros where nothing comes back.
            let left = n - done, piece = left > 65536 ? 65536 : 4096
            if left <= max(4096, block) {
                // Every read fails once a card has been pulled out, so ask about the card itself.
                var b: UInt32 = 0
                if block > 1, ioctl(fd, 0x4004_6418, &b) != 0 { throw RecoveryError.cardGone }
                lock.withLock {
                    let r = Run(at: at + Int64(done), count: Int64(left))
                    if !bad.contains(where: { $0.at <= r.at && $0.end >= r.end }) { bad.append(r) }
                }
                return
            }
            var o = done
            while o < n { let k = min(piece, n - o); try fill(&buf, i + o, at + Int64(o), k); o += k }
            return
        }
    }
}

/// A stretch of bytes on the card.
public struct Run: Sendable, Equatable, Hashable {
    public var at: Int64
    public var count: Int64
    public var end: Int64 { at + count }
    public init(at: Int64, count: Int64) { self.at = at; self.count = count }
    func overlaps(_ o: Run) -> Bool { at < o.end && o.at < end }
}

/// Keeps recently read parts of the card, because looking into a file means jumping around in it.
final class Reader {
    let source: CardSource
    private static let page = 1 << 20
    private var pages: [Int64: [UInt8]] = [:]
    private var order: [Int64] = []
    init(_ s: CardSource) { source = s }

    private func load(_ n: Int64) throws -> [UInt8] {
        if let p = pages[n] { return p }
        let p = try source.read(n * Int64(Self.page), Self.page)
        pages[n] = p
        order.append(n)
        if order.count > 64 { pages[order.removeFirst()] = nil }
        return p
    }

    func read(_ at: Int64, _ count: Int) throws -> [UInt8] {
        guard at >= 0, at < source.size, count > 0 else { return [] }
        let n = Int(min(Int64(count), source.size - at))
        var out: [UInt8] = []
        out.reserveCapacity(n)
        while out.count < n {
            let p = at + Int64(out.count), k = p / Int64(Self.page), i = Int(p % Int64(Self.page))
            let d = try load(k)
            guard i < d.count else { break }
            out += d[i..<min(d.count, i + n - out.count)]
        }
        return out
    }
}

/// The bytes of one file, wherever they lie on the card. Stretches are worked out as they are needed.
final class Body {
    let reader: Reader
    private(set) var runs: [Run] = []
    private var starts: [Int64] = []
    private var known: Int64 = 0
    private var next: (() -> Run?)?
    let limit: Int64

    init(_ r: Reader, limit: Int64 = .max, next: @escaping () -> Run?) { reader = r; self.limit = limit; self.next = next }
    convenience init(_ r: Reader, _ runs: [Run]) {
        var i = 0
        self.init(r) { defer { i += 1 }; return i < runs.count ? runs[i] : nil }
    }

    /// Works out where the first `n` bytes lie, and says how many there are.
    @discardableResult
    func reach(_ n: Int64) -> Int64 {
        let n = min(n, limit)
        while known < n, let f = next {
            guard let r = f() else { next = nil; break }
            if let l = runs.last, l.end == r.at { runs[runs.count - 1].count += r.count } else { runs.append(r); starts.append(known) }
            known += r.count
        }
        return min(known, n)
    }

    func read(_ at: Int64, _ count: Int) throws -> [UInt8] {
        guard at >= 0, count > 0, at < limit else { return [] }
        let to = reach(at + Int64(count))
        guard to > at else { return [] }
        var i = starts.partitioningIndex { $0 > at } - 1, p = at
        var out: [UInt8] = []
        while p < to, i < runs.count {
            let off = p - starts[i], n = Int(min(runs[i].count - off, to - p))
            let d = try reader.read(runs[i].at + off, n)
            out += d
            if d.count < n { break }
            p += Int64(n)
            i += 1
        }
        return out
    }

    /// Where the first `n` bytes lie.
    func runs(_ n: Int64) -> [Run] {
        reach(n)
        var left = n, out: [Run] = []
        for r in runs where left > 0 { let k = min(r.count, left); out.append(Run(at: r.at, count: k)); left -= k }
        return out
    }
}

extension Array {
    func partitioningIndex(_ p: (Element) -> Bool) -> Int {
        var lo = 0, hi = count
        while lo < hi { let m = (lo + hi) / 2; if p(self[m]) { hi = m } else { lo = m + 1 } }
        return lo
    }
}

struct Bits {
    private var w: [UInt64]
    init(_ n: Int) { w = Array(repeating: 0, count: n / 64 + 1) }
    subscript(_ i: Int) -> Bool {
        get { i >= 0 && i / 64 < w.count && w[i / 64] >> UInt64(i % 64) & 1 == 1 }
        set { guard i >= 0, i / 64 < w.count else { return }; if newValue { w[i / 64] |= 1 << UInt64(i % 64) } else { w[i / 64] &= ~(1 << UInt64(i % 64)) } }
    }
}

extension Array where Element == UInt8 {
    func le16(_ i: Int) -> Int { i >= 0 && i + 2 <= count ? Int(self[i]) | Int(self[i + 1]) << 8 : 0 }
    func le32(_ i: Int) -> Int { le16(i) | le16(i + 2) << 16 }
    func le64(_ i: Int) -> Int64 { Int64(truncatingIfNeeded: UInt64(le32(i)) | UInt64(le32(i + 4)) << 32) }
    func be16(_ i: Int) -> Int { i >= 0 && i + 2 <= count ? Int(self[i]) << 8 | Int(self[i + 1]) : 0 }
    func be32(_ i: Int) -> Int { be16(i) << 16 | be16(i + 2) }
    func be64(_ i: Int) -> Int64 { Int64(truncatingIfNeeded: UInt64(be32(i)) << 32 | UInt64(be32(i + 4))) }
    func has(_ s: String, at i: Int = 0) -> Bool { let u = Array(s.utf8); return i >= 0 && i + u.count <= count && self[i..<i + u.count].elementsEqual(u) }
    func ascii(_ i: Int, _ n: Int) -> String { i >= 0 && i + n <= count ? String(decoding: self[i..<i + n], as: UTF8.self) : "" }
}
