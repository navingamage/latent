import AppKit
import SwiftUI
import Testing
@testable import Latent
@testable import LatentCore

/// The app from the inside, with its windows off screen. LATENT_SHOTS names a folder for pictures of them.
@Suite(.serialized) struct AppTests {
    static func card(_ k: TestCard.Kind = .exfat) async throws -> (TestCard, [String: Data]) {
        let c = try TestCard(k)
        var o: [String: Data] = [:]
        for n in 1...8 { o["DCIM/100CANON/IMG_000\(n).JPG"] = Sample.photo(n) }
        o["DCIM/101CANON/IMG_0010.HEIC"] = Sample.photo(10, .heic)
        o["DCIM/101CANON/MVI_0012.MOV"] = try await Sample.movie(12)
        for (p, d) in o.sorted(by: { $0.key < $1.key }) { try c.write(p, d) }
        for p in o.keys where !p.contains("0008") { try c.erase(p) }
        return (c, o)
    }

    private func wait(_ what: String, _ t: Double = 20, _ p: () -> Bool) async throws {
        let end = Date().addingTimeInterval(t)
        while !p() { if Date() > end { Issue.record("waited too long for \(what)"); throw RecoveryError.cancelled }; try await Task.sleep(for: .milliseconds(50)) }
    }

    private func brightness(_ i: NSImage) -> Int {
        let c = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        c.draw(i.cgImage(forProposedRect: nil, context: nil, hints: nil)!, in: CGRect(x: 0, y: 0, width: 8, height: 8))
        return UnsafeRawBufferPointer(start: c.data!, count: 256).enumerated().filter { $0.offset % 4 != 3 }.reduce(0) { $0 + Int($1.element) } / 192
    }

    private func show(_ v: some View, _ name: String, _ size: CGSize = CGSize(width: 980, height: 680), dark: Bool = false, settle: Double = 1.2) async throws {
        let w = NSWindow(contentRect: CGRect(origin: CGPoint(x: -4000, y: -4000), size: size), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.contentView = NSHostingView(rootView: v.frame(width: size.width, height: size.height))
        w.orderBack(nil)
        try await Task.sleep(for: .seconds(settle))
        let c = w.contentView!
        #expect(c.fittingSize.width <= size.width + 1 && c.fittingSize.height <= size.height + 1, "\(name) does not fit: \(c.fittingSize)")
        if let to = ProcessInfo.processInfo.environment["LATENT_SHOTS"], let r = c.bitmapImageRepForCachingDisplay(in: c.bounds) {
            c.cacheDisplay(in: c.bounds, to: r)
            try r.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: to).appendingPathComponent(name + ".png"))
        }
        w.close()
    }

    @Test func wholeJourney() async throws {
        let (c, o) = try await Self.card()
        c.eject()
        let m = Model()
        try await show(MainView(model: m), "1-choose")
        m.scan(image: c.file)
        #expect(m.stage == .scanning)
        try await wait("the scan") { m.stage == .results }
        #expect(m.lost.count == 9 && m.picked.count == 9 && m.shown.count == 9)
        #expect(m.groups.map(\.name) == ["DCIM/100CANON", "DCIM/101CANON"])
        m.showOnCard = true
        #expect(m.shown.count == 10 && m.picked.count == 9)
        for dark in [false, true] { try await show(MainView(model: m), "2-results-\(dark)", dark: dark, settle: 2.5) }
        try await show(MainView(model: m), "3-narrow", CGSize(width: 720, height: 500))
        for (i, f) in m.groups.flatMap(\.files).enumerated() where [0, 8, 9].contains(i) { try await show(PreviewView(model: m, file: f), "4-preview-\(f.ext)", CGSize(width: 760, height: 540), settle: 2) }
        for f in m.files {
            let i = try #require(await m.thumbnails.make(f), "no picture of \(f.name)")
            #expect(brightness(i) > 20, "\(f.name) is drawn black")
        }

        let to = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: to) }
        await m.save(to: to)
        #expect(m.notice?.title == "Saved 9 files", "\(m.notice?.message ?? "")")
        let folder = try #require(m.notice?.reveal.first)
        for (p, d) in o where !p.contains("0008") { #expect(try Data(contentsOf: folder.appendingPathComponent(p)) == d, "\(p) was saved wrongly") }
        m.notice = nil
        m.leave()
        #expect(m.stage == .choosing && m.files.isEmpty && m.source == nil)
    }

    /// A card that is plugged in: found, taken off the desktop, read, and refused as a place to save.
    @Test func realDevice() async throws {
        UserDefaults.standard.set(true, forKey: "showDiskImages")
        defer { UserDefaults.standard.removeObject(forKey: "showDiskImages") }
        let (c, _) = try await Self.card(.fat32)
        let m = Model()
        try await wait("the card") { m.cards.refresh(); return m.cards.list.contains { $0.id == c.disk && $0.isMounted } }
        let card = try #require(m.cards.list.first { $0.id == c.disk })
        #expect(card.name == "CARD" && !m.cards.list.contains { $0.size > 10 << 30 }, "\(m.cards.list)")
        try await show(MainView(model: m), "5-card")
        // Something has a file open, so macOS will not let go of it.
        let held = try FileHandle(forReadingFrom: c.mount.appendingPathComponent("DCIM/100CANON/IMG_0008.JPG"))
        await m.scan(card)
        #expect(m.busyCard != nil && m.stage == .choosing)
        try held.close()
        m.busyCard = nil
        await m.scan(card)
        #expect(m.busyCard == nil && m.notice == nil, "\(m.notice?.message ?? "")")
        try await wait("the scan") { m.stage == .results }
        #expect(m.lost.count == 9)
        m.cards.refresh()
        #expect(m.cards.list.first { $0.id == c.disk }?.isMounted == false)
        m.leave()
        #expect(await m.cards.mount(card) == nil)
        try await wait("the card to come back") { m.cards.refresh(); return m.cards.list.contains { $0.id == c.disk && $0.isMounted } }
    }

    /// Copying a whole card, refusing to save onto it, and pulling it out before saving.
    @Test func copiesAndSurvivesRemoval() async throws {
        UserDefaults.standard.set(true, forKey: "showDiskImages")
        defer { UserDefaults.standard.removeObject(forKey: "showDiskImages") }
        let (c, _) = try await Self.card(.fat32)
        let m = Model()
        try await wait("the card") { m.cards.refresh(); return m.cards.list.contains { $0.id == c.disk && $0.isMounted } }
        let card = try #require(m.cards.list.first { $0.id == c.disk })
        #expect(Saver.isOnCard(c.mount, card.id))
        #expect(!Saver.isOnCard(FileManager.default.temporaryDirectory, card.id))
        #expect(await m.cards.unmount(card) == nil)

        let to = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: to) }
        let copy = to.appendingPathComponent("card.img")
        await m.copy(card, to: copy)
        #expect(m.notice?.title == "The card is copied", "\(m.notice?.message ?? "")")
        m.notice = nil
        m.scan(image: copy)
        try await wait("the scan of the copy") { m.stage == .results }
        #expect(m.lost.count == 9)
        // macOS will not let go of a disk image that is being read, so a card that stops answering is imitated by cutting its copy short.
        try FileHandle(forWritingTo: copy).truncate(atOffset: 0)
        await m.save(to: to)
        let n = try #require(m.notice)
        #expect(!n.title.hasPrefix("Saved"), "\(n.title): \(n.message)")
        #expect(try FileManager.default.contentsOfDirectory(atPath: to.path) == ["card.img"], "half-written files were left behind")
        m.leave()
        #expect(m.stage == .choosing)
    }

    /// Windows come and go while cards do too.
    @Test func watcherOutlivesItsOwner() async throws {
        weak var gone: Cards?
        do { let c = Cards(); gone = c; #expect(c.list.isEmpty) }
        #expect(gone == nil)
        let c = try TestCard(.fat16, megabytes: 20)
        c.eject()
        try await Task.sleep(for: .milliseconds(500))
    }

    @Test func nothingFound() async throws {
        let c = try TestCard(.exfat)
        c.eject()
        let m = Model()
        m.scan(image: c.file)
        try await wait("the scan") { m.stage == .results }
        #expect(m.files.isEmpty)
        try await show(MainView(model: m), "6-nothing")
        m.scan(image: URL(fileURLWithPath: "/nowhere.img"))
        #expect(m.notice != nil)
    }

    @Test func leavingStopsTheScan() async throws {
        let (c, _) = try await Self.card()
        c.eject()
        let m = Model()
        m.scan(image: c.file)
        m.leave()
        try await Task.sleep(for: .seconds(1))
        #expect(m.stage == .choosing && m.files.isEmpty)
        m.scan(image: c.file)
        m.stopScan()
        try await wait("the scan to stop") { m.stage == .results }
        #expect(m.result?.stoppedEarly == true)
    }

    /// The card arrives as a descriptor sent by another program, which is how macOS hands it over.
    @Test func takesADescriptor() throws {
        var pair: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        // sendmsg(1, one byte, SCM_RIGHTS carrying the descriptor of /etc/hosts)
        p.arguments = ["-e", #"open(F,"<","/etc/hosts"); my $b="x"; my $iov=pack("PQ",$b,1); my $c=pack("LllL",16,0xffff,1,fileno(F)); my $m=pack("QLx4PLx4PLl",0,0,$iov,1,$c,16,0); exit(syscall(28,1,$m,0)==1?0:1)"#]
        p.standardOutput = FileHandle(fileDescriptor: pair[1], closeOnDealloc: false)
        try p.run()
        close(pair[1])
        p.waitUntilExit()
        let fd = Cards.receive(pair[0])
        close(pair[0])
        try #require(p.terminationStatus == 0 && fd >= 0, "\(p.terminationStatus) \(fd)")
        let s = try CardSource(descriptor: fd)
        #expect(Data(try s.read(0, 1 << 16)) == (try Data(contentsOf: URL(fileURLWithPath: "/etc/hosts"))))
    }
}
