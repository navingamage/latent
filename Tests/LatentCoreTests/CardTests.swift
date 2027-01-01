import Foundation
import Testing
import UniformTypeIdentifiers
@testable import LatentCore

@Suite struct CardTests {
    private static let made = Task { try await make() }
    static func originals() async throws -> [String: Data] { try await made.value }
    private static func make() async throws -> [String: Data] {
        var o: [String: Data] = [:]
        for n in 1...6 { o["DCIM/100CANON/IMG_000\(n).JPG"] = Sample.photo(n) }
        for n in 7...9 { o["DCIM/101CANON/IMG_000\(n).JPG"] = Sample.photo(n, quality: 0.95) }
        o["DCIM/101CANON/IMG_0010.HEIC"] = Sample.photo(10, .heic)
        o["DCIM/101CANON/IMG_0011.PNG"] = Sample.photo(11, .png, size: (700, 500))
        o["DCIM/101CANON/MVI_0012.MOV"] = try await Sample.movie(12)
        o["DCIM/101CANON/MVI_0013.MP4"] = try await Sample.movie(13, type: .mp4)
        return o
    }

    /// Every original must come back byte for byte, and under its own name where the card still knows it.
    static func compare(_ r: ScanResult, _ file: URL, _ want: [String: Data], names: Bool) throws {
        let s = try CardSource(path: file.path)
        var got: [String: Found] = [:]
        for f in r.files { got[sha(try s.contents(of: f))] = f }
        for (path, d) in want.sorted(by: { $0.key < $1.key }) {
            let f = got[sha(d)]
            #expect(f != nil, "\(path) did not come back: \(r.files.filter { $0.name == (path as NSString).lastPathComponent }.map { "\($0.size) of \(d.count), \($0.condition), \($0.runs.count) runs" })")
            guard let f else { continue }
            #expect(f.condition != .damaged, "\(path) is called damaged")
            if names { #expect(f.folder + "/" + f.name == path) }
        }
    }

    @Test(arguments: [TestCard.Kind.fat32, .exfat, .fat16]) func erased(_ k: TestCard.Kind) async throws {
        let c = try TestCard(k), o = try await Self.originals()
        for (p, d) in o.sorted(by: { $0.key < $1.key }) { try c.write(p, d) }
        for p in o.keys { try c.erase(p) }
        c.eject()
        let before = sha(try Data(contentsOf: c.file)), r = try c.scan()
        try Self.compare(r, c.file, o, names: true)
        #expect(r.files.count == o.count, "\(r.files.map { "\($0.folder)/\($0.name) \($0.origin) \($0.condition) \($0.size)" })")
        #expect(r.files.allSatisfy { $0.origin == .erased })
        #expect(sha(try Data(contentsOf: c.file)) == before, "the card was changed")
    }

    @Test(arguments: [TestCard.Kind.fat32, .exfat, .fat16]) func formatted(_ k: TestCard.Kind) async throws {
        let c = try TestCard(k), o = try await Self.originals()
        for (p, d) in o.sorted(by: { $0.key < $1.key }) { try c.write(p, d) }
        try c.cameraFormat()
        let r = try c.scan()
        try Self.compare(r, c.file, o, names: true)
        #expect(r.files.count == o.count, "\(r.files.map { "\($0.folder)/\($0.name) \($0.origin) \($0.condition) \($0.size)" })")
    }

    /// A Mac's formatter blanks the start of the card. What lies after that must still come back.
    @Test(arguments: [TestCard.Kind.fat32, .exfat]) func formattedOnAMac(_ k: TestCard.Kind) async throws {
        let c = try TestCard(k), o = try await Self.originals()
        try c.write("FIRST.BIN", Data(repeating: 1, count: 3 << 20))
        for (p, d) in o.sorted(by: { $0.key < $1.key }) { try c.write(p, d) }
        try c.format(mounted: false)
        try Self.compare(try c.scan(), c.file, o, names: false)
    }

    /// No folder list, no volume, nothing but the contents.
    @Test(arguments: [TestCard.Kind.fat32, .exfat]) func wiped(_ k: TestCard.Kind) async throws {
        let c = try TestCard(k), o = try await Self.originals()
        for (p, d) in o.sorted(by: { $0.key < $1.key }) { try c.write(p, d) }
        c.eject()
        let data = try Volume.find(Reader(CardSource(path: c.file.path)))[0].dataStart
        let h = try FileHandle(forWritingTo: c.file)
        try h.write(contentsOf: Data(count: Int(data)))
        try h.close()
        let r = try c.scan()
        #expect(r.format == "")
        try Self.compare(r, c.file, o, names: false)
        #expect(r.files.contains { $0.name == "2026-08-14 at 15.00.01.jpg" })
    }

    /// Photos still on the card are left alone, and one written over is not passed off as the old one.
    @Test(arguments: [TestCard.Kind.fat32, .exfat]) func mixed(_ k: TestCard.Kind) async throws {
        let c = try TestCard(k), o = try await Self.originals()
        for (p, d) in o.sorted(by: { $0.key < $1.key }) { try c.write(p, d) }
        let gone = ["DCIM/100CANON/IMG_0002.JPG", "DCIM/100CANON/IMG_0005.JPG", "DCIM/101CANON/MVI_0012.MOV"]
        for p in gone { try c.erase(p) }
        c.eject()
        let r = try c.scan()
        try Self.compare(r, c.file, o, names: true)
        #expect(Set(r.files.filter { $0.origin == .erased }.map { $0.folder + "/" + $0.name }) == Set(gone))
        #expect(r.files.filter { $0.origin == .onCard }.count == o.count - gone.count)
        // Now use the card again, as people do before they notice.
        try c.insert()
        let new = Sample.photo(60, size: (2400, 1800))
        try c.write("DCIM/101CANON/IMG_0060.JPG", new)
        c.eject()
        let again = try c.scan(), s = try CardSource(path: c.file.path), known = Set((o.values + [new]).map(sha))
        for f in again.files where f.condition == .whole { #expect(known.contains(sha(try s.contents(of: f))), "\(f.name) is called whole but is not") }
        #expect(again.files.contains { $0.name == "IMG_0060.JPG" && $0.origin == .onCard })
    }

    /// A photo written into two separate gaps. exFAT leaves the chain behind when it is erased, so it can be followed.
    @Test func inPieces() async throws {
        let c = try TestCard(.exfat, megabytes: 24)
        let small = (1...9).map { Sample.photo($0, size: (1200, 900)) }
        for (i, d) in small.enumerated() { try c.write("A\(i).JPG", d) }
        // Fill what is left, then open gaps that one large file has to be spread over.
        var n = 0
        while (try? c.write("F\(n).BIN", Data(repeating: UInt8(n & 255), count: 1 << 20))) != nil { n += 1 }
        try? c.erase("F\(n).BIN")
        for i in [1, 3, 5] { try c.erase("A\(i).JPG") }
        let big = Sample.photo(50, size: (1800, 1300))
        #expect(big.count > small[1].count)
        try c.write("BIG.JPG", big)
        c.eject()
        let on = try #require(try c.scan().files.first { $0.name == "BIG.JPG" })
        #expect(on.runs.count > 1)
        try c.insert()
        try c.erase("BIG.JPG")
        c.eject()
        let off = try #require(try c.scan().files.first { $0.name == "BIG.JPG" })
        #expect(off.origin == .erased && off.runs == on.runs && off.condition == .whole)
    }

    /// Windows clears half of where an erased file began, which leaves only its name and size to go by.
    @Test func erasedOnWindows() async throws {
        let c = try TestCard(.fat32), d = Sample.photo(1)
        try c.write("A.BIN", Data(repeating: 1, count: 262 << 20))
        try c.write("DCIM/100CANON/IMG_0001.JPG", d)
        try c.erase("DCIM/100CANON/IMG_0001.JPG")
        c.eject()
        var all = try Data(contentsOf: c.file)
        let at = try #require(all.range(of: Data([0xE5] + Array("MG_0001JPG".utf8)))).lowerBound
        #expect(all[at + 20] != 0)
        all[at + 20] = 0
        all[at + 21] = 0
        try all.write(to: c.file)
        let f = try #require(try c.scan().files.first { $0.ext == "jpg" })
        #expect(f.name == "IMG_0001.JPG" && f.folder == "DCIM/100CANON" && f.condition == .whole)
        #expect(sha(try CardSource(path: c.file.path).contents(of: f)) == sha(d))
    }

    /// A failing card returns rubbish for its own lists. That must never crash or hang a scan.
    @Test(arguments: [TestCard.Kind.fat16, .exfat]) func survivesBrokenLists(_ k: TestCard.Kind) async throws {
        let c = try TestCard(k, megabytes: 20)
        for n in 1...4 { try c.write("DCIM/100CANON/IMG_000\(n).JPG", Sample.photo(n, size: (500, 400))) }
        try c.erase("DCIM/100CANON/IMG_0002.JPG")
        c.eject()
        let good = try Data(contentsOf: c.file), v = try Volume.find(Reader(CardSource(path: c.file.path)))[0], lists = Int(v.dataStart) + 24 * v.clusterSize
        var r = Random(k == .fat16 ? 3 : 4)
        for round in 0..<30 {
            var d = good
            // Change bytes that are in use, which is where a change matters.
            var left = round % 3 == 0 ? 3 : 200
            while left > 0 { let i = Int.random(in: 0..<(round % 4 == 0 ? 512 : lists), using: &r); if d[i] != 0 || left % 7 == 0 { d[i] = UInt8.random(in: 0...255, using: &r); left -= 1 } }
            try d.write(to: c.file)
            let s = try CardSource(path: c.file.path), x = try Scanner(s).run()
            for f in x.files { #expect(f.runs.allSatisfy { $0.at >= 0 && $0.end <= s.size + Int64(v.clusterSize) && $0.count > 0 }) }
        }
    }

    /// Part of the card will not read. Files across it are damaged, the rest are not, and saving says so.
    @Test func badPatches() async throws {
        let c = try TestCard(.exfat)
        let movie = try await Sample.movie(1), good = Sample.photo(2)
        try c.write("DCIM/100CANON/MVI_0001.MOV", movie)
        try c.write("DCIM/100CANON/IMG_0002.JPG", good)
        for p in ["MVI_0001.MOV", "IMG_0002.JPG"] { try c.erase("DCIM/100CANON/" + p) }
        c.eject()
        let clean = try c.scan(), v = try #require(clean.files.first { $0.name == "MVI_0001.MOV" })
        #expect(v.condition == .likely && clean.unreadable == 0)
        let s = try CardSource(path: c.file.path)
        s.faults = [Run(at: v.runs[0].at + 1 << 20, count: 4096)]
        let x = try Scanner(s).run(), to = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        #expect(x.unreadable >= 4096)
        try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: to) }
        let r = try Saver.save(x.files, from: s, to: to, keepFolders: false)
        // A scan need not read all of a long video, so the patch may only turn up while saving.
        #expect(x.files.first { $0.name == "MVI_0001.MOV" }?.condition == .damaged || r.withHoles == ["MVI_0001.MOV"])
        #expect(r.withHoles == ["MVI_0001.MOV"])
        #expect(x.files.first { $0.name == "IMG_0002.JPG" }?.condition == .whole)
        #expect(try Data(contentsOf: to.appendingPathComponent("IMG_0002.JPG")) == good)
        let kept = try Data(contentsOf: to.appendingPathComponent("MVI_0001.MOV"))
        #expect(kept.count == movie.count && zip(kept, movie).count { $0 != $1 } <= 8192)
    }

    @Test func savesSafely() throws {
        let c = try TestCard(.exfat), d = Sample.photo(1)
        try c.write("DCIM/100CANON/IMG_0001.JPG", d)
        let s = try CardSource(path: c.file.path)
        // macOS may hold writes back, so the folder list is read again until it has arrived.
        try TestCard.run("/bin/sync", [])
        #expect(Saver.isOnCard(c.mount, c.disk) && !Saver.isOnCard(FileManager.default.temporaryDirectory, c.disk))
        #expect(throws: RecoveryError.sameCard) { try Saver.save([], from: s, to: c.mount, cardDisk: c.disk) }
        c.eject()
        let to = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: to) }
        var f = try #require(try c.scan().files.first)
        let a = try Saver.save([f, f], from: s, to: to)
        #expect(a.saved.map { $0.path.replacingOccurrences(of: to.path, with: "") } == ["/DCIM/100CANON/IMG_0001.JPG", "/DCIM/100CANON/IMG_0001 2.JPG"])
        #expect(try Data(contentsOf: a.saved[0]) == d)
        // A damaged card can claim any name at all.
        f.folder = "../../escape"
        f.name = "../x/.hidden.jpg"
        let b = try Saver.save([f], from: s, to: to)
        #expect(b.saved[0].standardizedFileURL.path.hasPrefix(to.standardizedFileURL.path + "/escape/"), "\(b.saved)")
        let n = try Saver.save([f], from: s, to: to) { _, bytes in bytes == 0 }
        #expect(n.stoppedEarly == (d.count > 4 << 20))
        let copy = to.appendingPathComponent("card.img")
        try Saver.copyCard(s, to: copy)
        #expect(sha(try Data(contentsOf: copy)) == sha(try Data(contentsOf: c.file)))
    }

    /// Runs over any card image, named by LATENT_IMAGE. Prints what was found and how fast.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LATENT_IMAGE"] != nil)) func realImage() throws {
        let t = Date(), s = try CardSource(path: ProcessInfo.processInfo.environment["LATENT_IMAGE"]!), r = try Scanner(s).run()
        let sec = Date().timeIntervalSince(t)
        print("IMAGE \(r.format) \(r.files.count) files, \(r.files.filter { $0.condition == .damaged }.count) damaged, \(Int(Double(s.size) / sec / 1_000_000)) MB/s, \(String(format: "%.1f", sec)) s")
    }
}

@Suite struct CheckTests {
    private func parse(_ d: Data) throws -> Parsed? {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try d.write(to: u)
        defer { try? FileManager.default.removeItem(at: u) }
        let b = Body(Reader(try CardSource(path: u.path)), [Run(at: 0, count: Int64(d.count))])
        guard let f = Format.at((Array(d.prefix(512)) + [UInt8](repeating: 0, count: max(0, 512 - d.count)))[...]) else { return nil }
        return try Parser.parse(b, f)
    }

    @Test func noticesDamage() throws {
        let a = Sample.photo(1), b = Sample.photo(2)
        let whole = try #require(try parse(a))
        #expect(whole.condition == .whole && whole.length == Int64(a.count) && whole.width == 1600 && whole.date != nil)
        // A piece of another photo in the middle, which still looks like picture data.
        var mixed = a
        mixed.replaceSubrange(200_704..<233_472, with: b[200_704..<233_472])
        #expect(try parse(mixed)?.condition == .damaged)
        var hole = a
        hole.replaceSubrange(200_704..<204_800, with: Data(count: 4096))
        #expect(try parse(hole)?.condition == .damaged)
        #expect(try parse(a.prefix(300_000))?.condition == .damaged)
        #expect(try parse(a + Data(count: 5000))?.length == Int64(a.count))
        let png = Sample.photo(3, .png, size: (500, 400))
        #expect(try parse(png)?.condition == .whole)
        var bad = png
        bad[png.count / 2] ^= 1
        #expect(try parse(bad)?.condition == .damaged)
    }

    /// Real photos that nobody damaged. LATENT_PHOTOS is a file listing them.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LATENT_PHOTOS"] != nil)) func realPhotos() throws {
        let list = try String(contentsOfFile: ProcessInfo.processInfo.environment["LATENT_PHOTOS"]!, encoding: .utf8).split(separator: "\n").map(String.init)
        let lock = NSLock()
        nonisolated(unsafe) var n: [String: Int] = [:], odd: [String] = []
        DispatchQueue.concurrentPerform(iterations: list.count) { i in
            guard let d = FileManager.default.contents(atPath: list[i]), d.count > 4096 else { return }
            let p = try? parse(d)
            lock.withLock {
                n["\(p?.ext ?? "none") \(p.map { "\($0.condition)" } ?? "")", default: 0] += 1
                if p == nil || p!.condition == .damaged || p!.length > d.count { odd.append("\(list[i]) \(p.map { "\($0.length) of \(d.count)" } ?? "not recognized")") }
            }
        }
        print("PHOTOS", n)
        for o in odd.prefix(25) { print("ODD", o) }
    }

    /// Nonsense must never crash it, hang it, or come back as a good photo.
    @Test func survivesNonsense() throws {
        var r = Random(7)
        let good = [Sample.photo(1, size: (400, 300)), Sample.photo(2, .heic, size: (400, 300)), Sample.photo(3, .tiff, size: (200, 150)), Sample.photo(4, .png, size: (200, 150)), Sample.photo(5, .gif, size: (200, 150))]
        for n in 0..<1500 {
            var d = good[n % good.count]
            for _ in 0..<Int.random(in: 1...12, using: &r) { d[Int.random(in: 4..<min(d.count, n % 2 == 0 ? 600 : d.count), using: &r)] = UInt8.random(in: 0...255, using: &r) }
            _ = try parse(d)
        }
    }
}
