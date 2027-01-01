import Foundation

extension CardSource {
    /// A file's contents, or as much of the start as `most` allows.
    public func contents(of f: Found, most: Int = .max) throws -> Data {
        var out = Data()
        for r in f.runs where out.count < most {
            var at = r.at
            while at < r.end, out.count < most {
                let d = try read(at, Int(min(r.end - at, 4 << 20, Int64(most - out.count))))
                guard !d.isEmpty else { return out }
                out.append(contentsOf: d)
                at += Int64(d.count)
            }
        }
        return out
    }
}

extension CardSource {
    /// Some of a file, from any place in it.
    public func part(of f: Found, from: Int64, count: Int) throws -> Data {
        var skip = from
        for r in f.runs {
            if skip >= r.count { skip -= r.count; continue }
            return Data(try read(r.at + skip, Int(min(Int64(count), r.count - skip))))
        }
        return Data()
    }
}

public struct SaveReport: Sendable {
    public var saved: [URL] = []
    public var failed: [(name: String, why: String)] = []
    /// Saved, with blank patches where the card would not read.
    public var withHoles: [String] = []
    public var stoppedEarly = false
}

public enum Saver {
    /// Copies files off the card. `cardDisk` is the card's name, such as "disk4", so that it can refuse to save onto it.
    @discardableResult
    public static func save(_ files: [Found], from s: CardSource, to folder: URL, cardDisk: String? = nil, keepFolders: Bool = true, progress: (_ files: Int, _ bytes: Int64) -> Bool = { _, _ in true }) throws -> SaveReport {
        try check(folder, needs: files.reduce(0) { $0 + $1.size }, cardDisk)
        var out = SaveReport(), bytes: Int64 = 0
        let fm = FileManager.default
        for (i, f) in files.enumerated() {
            guard progress(i, bytes) else { out.stoppedEarly = true; break }
            var target: URL?
            do {
                var dir = folder
                // Folder names come from a card that may be damaged, so none may lead out of the chosen folder.
                if keepFolders { for p in f.folder.split(separator: "/") where p != ".." && p != "." { dir.appendPathComponent(safe(String(p)), isDirectory: true) } }
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let (u, h) = try create(dir, safe(f.name))
                target = u
                defer { try? h.close() }
                for r in f.runs {
                    var at = r.at
                    while at < r.end {
                        guard progress(i, bytes) else { throw RecoveryError.cancelled }
                        let d = try s.read(at, Int(min(r.end - at, 4 << 20)))
                        guard !d.isEmpty else { throw RecoveryError.cannotSave("The card ends before the file does.") }
                        try h.write(contentsOf: Data(d))
                        at += Int64(d.count)
                        bytes += Int64(d.count)
                    }
                }
                if let d = f.date { try? fm.setAttributes([.creationDate: d, .modificationDate: d], ofItemAtPath: u.path) }
                out.saved.append(u)
                if s.hasHoles(f) { out.withHoles.append(u.lastPathComponent) }
            } catch {
                // Never leave half a file that looks like a saved one.
                if let u = target { try? fm.removeItem(at: u) }
                if error as? RecoveryError == .cancelled { out.stoppedEarly = true; break }
                if error as? RecoveryError == .cardGone { throw error }
                out.failed.append((f.name, error.localizedDescription))
            }
        }
        return out
    }

    /// Copies the whole card into a file, so that a failing card need only be read once.
    public static func copyCard(_ s: CardSource, to file: URL, cardDisk: String? = nil, progress: (Int64) -> Bool = { _ in true }) throws {
        try check(file.deletingLastPathComponent(), needs: s.size, cardDisk)
        let part = file.appendingPathExtension("part")
        guard FileManager.default.createFile(atPath: part.path, contents: nil), let h = try? FileHandle(forWritingTo: part) else { throw RecoveryError.cannotSave("The folder does not allow it.") }
        do {
            var at: Int64 = 0
            while at < s.size {
                guard progress(at) else { throw RecoveryError.cancelled }
                let d = try s.read(at, 4 << 20)
                guard !d.isEmpty else { throw RecoveryError.cardGone }
                try h.write(contentsOf: Data(d))
                at += Int64(d.count)
            }
            try h.close()
            if FileManager.default.fileExists(atPath: file.path) { _ = try FileManager.default.replaceItemAt(file, withItemAt: part) } else { try FileManager.default.moveItem(at: part, to: file) }
        } catch {
            try? h.close()
            try? FileManager.default.removeItem(at: part)
            throw error
        }
    }

    public static func isOnCard(_ folder: URL, _ cardDisk: String?) -> Bool {
        var st = statfs()
        guard let c = cardDisk, statfs(folder.path, &st) == 0 else { return false }
        let from = withUnsafeBytes(of: &st.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return from == "/dev/" + c || from.hasPrefix("/dev/" + c + "s")
    }

    private static func check(_ folder: URL, needs n: Int64, _ card: String?) throws {
        if isOnCard(folder, card) { throw RecoveryError.sameCard }
        if let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, free > 0, free < n + 50 << 20 { throw RecoveryError.noSpace(needed: n, free: free) }
    }

    private static func safe(_ n: String) -> String {
        let s = String(n.map { $0 == "/" || $0 == ":" || $0 == "\0" || $0.isNewline ? "_" : $0 }.prefix(200))
        return s.isEmpty ? "Recovered" : s.hasPrefix(".") ? "_" + s.dropFirst() : s
    }

    /// Makes a new file, never replacing one that is there.
    private static func create(_ dir: URL, _ name: String) throws -> (URL, FileHandle) {
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        for n in 1...100_000 {
            let u = dir.appendingPathComponent(n == 1 ? name : "\(stem) \(n)" + (ext.isEmpty ? "" : "." + ext))
            let fd = open(u.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            if fd >= 0 { return (u, FileHandle(fileDescriptor: fd, closeOnDealloc: true)) }
            guard errno == EEXIST else { throw RecoveryError.cannotSave(String(cString: strerror(errno))) }
        }
        throw RecoveryError.cannotSave("Too many files have the same name.")
    }
}
