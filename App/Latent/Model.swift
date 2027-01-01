import AppKit
import LatentCore
import UniformTypeIdentifiers

/// Runs slow work on a thread of its own, and not on the few that Swift's tasks share.
nonisolated func onOwnThread<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { c in DispatchQueue.global(qos: .userInitiated).async { c.resume(returning: work()) } }
}

nonisolated final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var isSet: Bool { lock.withLock { on } }
    func set() { lock.withLock { on = true } }
}

/// What the window is doing.
@Observable final class Model {
    enum Stage { case choosing, scanning, results }
    struct Notice: Identifiable { let id = UUID(); var title: String; var message: String; var reveal: [URL] = [] }
    struct Job { var title: String; var done = 0.0; var detail = ""; let stop = Flag() }
    enum Kind: String, CaseIterable { case all = "All", photos = "Photos", videos = "Videos" }

    let cards = Cards()
    private(set) var stage = Stage.choosing
    private(set) var card: Card?
    private(set) var title = ""
    private(set) var source: CardSource?
    private(set) var files: [Found] = []
    private(set) var result: ScanResult?
    private(set) var opening = false
    var progress = 0.0
    var timeLeft = ""
    var chosen: Set<Int64> = []
    var kind = Kind.all
    var showOnCard = false
    var showSmall = false
    var showDamaged = true
    var notice: Notice?
    var job: Job?
    var preview: Found?
    /// A card that something else is using, and why. Set while asking whether to go on.
    var busyCard: (card: Card, why: String)?
    let thumbnails = Thumbnails()
    private var stop = Flag()
    private var began = Date()

    // MARK: Scanning

    func scan(_ c: Card, anyway: Bool = false) async {
        guard !opening else { return }
        opening = true
        defer { opening = false }
        if c.isMounted, !anyway, let why = await cards.unmount(c) { busyCard = (c, why); return }
        let r = await onOwnThread { Result { try Cards.open(c.id) } }
        switch r {
        case .success(let s): card = c; begin(s, c.name)
        case .failure(let e):
            if e as? RecoveryError != .cancelled { notice = Notice(title: "The card could not be opened", message: e.localizedDescription) }
        }
    }

    func scan(image u: URL) {
        do { card = nil; begin(try CardSource(path: u.path), u.lastPathComponent) } catch { notice = Notice(title: "The file could not be opened", message: error.localizedDescription) }
    }

    private func begin(_ s: CardSource, _ name: String) {
        source = s
        title = name
        files = []
        chosen = []
        result = nil
        progress = 0
        timeLeft = ""
        kind = .all
        showOnCard = false
        showSmall = false
        showDamaged = true
        thumbnails.start(s)
        stage = .scanning
        began = Date()
        let flag = Flag(), batch = Batch()
        stop = flag
        Task {
            let timer = Task { while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(300)); take(batch, flag) } }
            let r = await onOwnThread { Result { try Scanner(s).run(progress: { batch.set($0); return !flag.isSet }, found: { batch.add($0) }) } }
            timer.cancel()
            guard stop === flag, stage == .scanning else { return }
            take(batch, flag)
            switch r {
            case .success(let x):
                let old = Set(files.map(\.id))
                files = x.files
                chosen.formUnion(x.files.filter { !old.contains($0.id) && wanted($0) }.map(\.id))
                chosen.formIntersection(x.files.map(\.id))
                result = x
                if lost.isEmpty, !x.files.isEmpty { showOnCard = true }
            case .failure(let e):
                // What was found before the card went away is still worth showing, but it cannot be saved without the card.
                result = ScanResult()
                notice = Notice(title: "The scan stopped", message: e.localizedDescription)
            }
            stage = .results
        }
    }

    private func take(_ b: Batch, _ f: Flag) {
        guard stop === f, stage == .scanning else { return }
        let (new, p) = b.drain()
        files += new
        chosen.formUnion(new.filter(wanted).map(\.id))
        guard let p, p.total > 0 else { return }
        progress = Double(p.done) / Double(p.total)
        let t = Date().timeIntervalSince(began)
        if progress > 0.02, t > 4 {
            let left = t / progress - t
            timeLeft = left < 60 ? "Less than a minute left" : left < 90 ? "About a minute left" : "About \(Int((left / 60).rounded())) minutes left"
        }
    }

    func stopScan() { stop.set() }

    /// Back to the list of cards.
    func leave() {
        stop.set()
        stop = Flag()
        thumbnails.stop()
        source = nil
        files = []
        chosen = []
        result = nil
        preview = nil
        card = nil
        stage = .choosing
        cards.refresh()
    }

    // MARK: What is shown

    /// Previews that cameras tuck away, and icons. Few people want them back.
    static func isSmall(_ f: Found) -> Bool { f.media == .photo && f.origin == .searched && f.width > 0 && max(f.width, f.height) <= 640 }
    private func wanted(_ f: Found) -> Bool { f.origin != .onCard && !Self.isSmall(f) }
    var lost: [Found] { files.filter { $0.origin != .onCard } }

    var shown: [Found] {
        files.filter { f in
            (showOnCard || f.origin != .onCard) && (showSmall || !Self.isSmall(f)) && (showDamaged || f.condition != .damaged) && (kind == .all || (kind == .photos) == (f.media == .photo))
        }
    }
    var groups: [(name: String, files: [Found])] {
        let g = Dictionary(grouping: shown) { $0.folder.isEmpty ? ($0.hasOwnName ? "Top of the card" : "Found without a folder") : $0.folder }
        return g.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { k in (k, g[k]!.sorted { ($0.name, $0.id) < ($1.name, $1.id) }) }
    }
    var picked: [Found] { shown.filter { chosen.contains($0.id) } }
    func count(_ p: (Found) -> Bool) -> Int { files.count(where: p) }

    // MARK: Saving

    func save() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Save Here"
        p.message = "Choose a folder on your Mac or another drive, not on the card."
        p.directoryURL = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
        guard p.runModal() == .OK, let u = p.url else { return }
        Task { await save(to: u) }
    }

    func save(to u: URL) async {
        guard let s = source, job == nil else { return }
        let list = picked, total = max(1, list.reduce(0) { $0 + $1.size }), id = card?.id
        if Saver.isOnCard(u, id) { notice = Notice(title: "Choose another folder", message: RecoveryError.sameCard.localizedDescription); return }
        let folder = u.appendingPathComponent(Self.free("Recovered from \(title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-"))", in: u), isDirectory: true)
        let j = Job(title: "Saving \(list.count) \(list.count == 1 ? "file" : "files")"), ticker = Ticker()
        job = j
        let timer = Task { while !Task.isCancelled { let t = ticker.now; job?.done = Double(t.1) / Double(total); job?.detail = "\(t.0) of \(list.count)"; try? await Task.sleep(for: .milliseconds(200)) } }
        let r = await onOwnThread { Result { () throws -> SaveReport in
            try Saver.save([], from: s, to: u, cardDisk: id)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return try Saver.save(list, from: s, to: folder, cardDisk: id) { ticker.set($0, $1); return !j.stop.isSet }
        } }
        timer.cancel()
        job = nil
        Self.removeIfEmpty(folder)
        switch r {
        case .success(let x):
            var m = x.stoppedEarly ? "You stopped before the rest were saved." : ""
            if !x.failed.isEmpty { m += "\(x.failed.count) could not be saved: " + x.failed.prefix(4).map { "\($0.name) (\($0.why))" }.joined(separator: ", ") + (x.failed.count > 4 ? " and more." : ".") }
            else if !x.stoppedEarly { m = "Open a few and check them before you use the card again." }
            if !x.withHoles.isEmpty { m += " Parts of the card would not read, so \(x.withHoles.count) \(x.withHoles.count == 1 ? "file has" : "files have") missing pieces: " + x.withHoles.prefix(4).joined(separator: ", ") + (x.withHoles.count > 4 ? " and more." : ".") }
            notice = Notice(title: x.saved.isEmpty ? "Nothing was saved" : "Saved \(x.saved.count) \(x.saved.count == 1 ? "file" : "files")", message: m, reveal: x.saved.isEmpty ? [] : [folder])
        case .failure(let e): notice = Notice(title: "Saving stopped", message: e.localizedDescription, reveal: FileManager.default.fileExists(atPath: folder.path) ? [folder] : [])
        }
    }

    /// The folder is made by this app just before saving. It goes again only if no file was saved in it.
    private static func removeIfEmpty(_ u: URL) {
        guard let all = FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        for case let f as URL in all where (try? f.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true { return }
        try? FileManager.default.removeItem(at: u)
    }

    private static func free(_ n: String, in u: URL) -> String { (1...).lazy.map { $0 == 1 ? n : "\(n) \($0)" }.first { !FileManager.default.fileExists(atPath: u.appendingPathComponent($0).path) }! }

    /// Reads a failing card once, into a file that can be scanned as often as needed.
    func copy(_ c: Card) async {
        if c.isMounted, let why = await cards.unmount(c) { notice = Notice(title: "The card is in use", message: why + " Close anything that has files from the card open, then try again."); return }
        let p = NSSavePanel()
        p.nameFieldStringValue = c.name + ".img"
        p.message = "The copy takes as much room as the whole card: \(ByteCountFormatter.string(fromByteCount: c.size, countStyle: .file))."
        p.prompt = "Copy Card"
        if p.runModal() == .OK, let u = p.url { await copy(c, to: u) }
    }

    func copy(_ c: Card, to u: URL) async {
        guard job == nil else { return }
        let j = Job(title: "Copying \(c.name)"), ticker = Ticker()
        job = j
        let timer = Task { while !Task.isCancelled { let t = ticker.now; job?.done = Double(t.1) / Double(c.size); job?.detail = ByteCountFormatter.string(fromByteCount: t.1, countStyle: .file) + " of " + ByteCountFormatter.string(fromByteCount: c.size, countStyle: .file); try? await Task.sleep(for: .milliseconds(200)) } }
        let r = await onOwnThread { Result { let s = try Cards.open(c.id); try Saver.copyCard(s, to: u, cardDisk: c.id) { ticker.set(0, $0); return !j.stop.isSet }; return s.unreadable.reduce(0) { $0 + $1.count } } }
        timer.cancel()
        job = nil
        switch r {
        case .success(let bad): notice = Notice(title: "The card is copied", message: (bad > 0 ? "\(ByteCountFormatter.string(fromByteCount: bad, countStyle: .file)) could not be read and is blank in the copy. " : "") + "Put the card away and use Scan a Card Copy from now on.", reveal: [u])
        case .failure(let e): if e as? RecoveryError != .cancelled { notice = Notice(title: "The card was not copied", message: e.localizedDescription) }
        }
    }

    func openImage() {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.diskImage, .data]
        p.message = "Choose a copy of a card, such as an .img or .dd file."
        p.prompt = "Scan"
        if p.runModal() == .OK, let u = p.url { scan(image: u) }
    }
}

/// Carries finds from the scanning thread to the window.
private nonisolated final class Batch: @unchecked Sendable {
    private let lock = NSLock()
    private var files: [Found] = [], last: ScanProgress?
    func add(_ f: Found) { lock.withLock { files.append(f) } }
    func set(_ p: ScanProgress) { lock.withLock { last = p } }
    func drain() -> ([Found], ScanProgress?) { lock.withLock { defer { files = [] }; return (files, last) } }
}

private nonisolated final class Ticker: @unchecked Sendable {
    private let lock = NSLock()
    private var v = (0, Int64(0))
    var now: (Int, Int64) { lock.withLock { v } }
    func set(_ a: Int, _ b: Int64) { lock.withLock { v = (a, b) } }
}
