import AVFoundation
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import LatentCore

nonisolated func sha(_ d: Data) -> String { SHA256.hash(data: d).prefix(8).map { String(format: "%02x", $0) }.joined() }

nonisolated struct Random: RandomNumberGenerator {
    var s: UInt64
    init(_ n: Int) { s = UInt64(n) &* 0x9E37_79B9_7F4A_7C15 | 1 }
    mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s }
}

/// Photos and recordings made up for the tests. Each number gives a different one, and always the same one.
nonisolated enum Sample {
    static func picture(_ n: Int, _ w: Int = 1600, _ h: Int = 1200) -> CGImage {
        var r = Random(n + 1)
        let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let p = c.data!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h { for x in 0..<w {
            let i = y * c.bytesPerRow + x * 4, noise = UInt8(truncatingIfNeeded: r.next()) & 31
            p[i] = UInt8((x + n * 40) * 200 / w & 127) &+ noise; p[i + 1] = UInt8(y * 200 / h & 127) &+ noise; p[i + 2] = UInt8((x + y + n * 90) / 9 & 127) &+ noise
        } }
        return c.makeImage()!
    }

    static func photo(_ n: Int, _ type: UTType = .jpeg, quality: Double = 0.85, size: (Int, Int) = (1600, 1200), more: [CFString: Any] = [:]) -> Data {
        let d = NSMutableData(), dst = CGImageDestinationCreateWithData(d, type.identifier as CFString, 1, nil)!
        var o: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality, kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: String(format: "2026:08:14 15:%02d:%02d", n / 60 % 60, n % 60)], kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Test"]]
        o.merge(more) { $1 }
        CGImageDestinationAddImage(dst, picture(n, size.0, size.1), o as CFDictionary)
        CGImageDestinationFinalize(dst)
        return d as Data
    }

    static func movie(_ n: Int, type: AVFileType = .mov, frames: Int = 24) async throws -> Data {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + (type == .mov ? ".mov" : ".mp4"))
        defer { try? FileManager.default.removeItem(at: u) }
        let w = try AVAssetWriter(outputURL: u, fileType: type)
        let i = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 640, AVVideoHeightKey: 480, AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 40_000_000]])
        let a = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: i, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 640, kCVPixelBufferHeightKey as String: 480])
        w.add(i)
        w.startWriting()
        w.startSession(atSourceTime: .zero)
        for f in 0..<frames {
            while !i.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var b: CVPixelBuffer?
            CVPixelBufferCreate(nil, 640, 480, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &b)
            CVPixelBufferLockBaseAddress(b!, [])
            let img = picture(n * 100 + f, 640, 480), from = img.dataProvider!.data! as Data, to = CVPixelBufferGetBaseAddress(b!)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRow(b!)
            for y in 0..<480 { for x in 0..<640 { for k in 0..<3 { to[y * row + x * 4 + k] = from[y * img.bytesPerRow + x * 4 + k] }; to[y * row + x * 4 + 3] = 255 } }
            CVPixelBufferUnlockBaseAddress(b!, [])
            guard a.append(b!, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: 24)) else { throw w.error ?? CocoaError(.fileWriteUnknown) }
        }
        i.markAsFinished()
        await w.finishWriting()
        let d = try Data(contentsOf: u)
        // A recording with nothing in it would make every test of it meaningless.
        guard d.count > 500_000 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "The test movie came out at \(d.count) bytes."]) }
        return d
    }
}

/// A card in a file, formatted and filled by macOS itself.
nonisolated final class TestCard {
    let file: URL
    private(set) var disk = ""
    private(set) var mount: URL!
    enum Kind { case fat32, exfat, fat16 }
    let kind: Kind

    init(_ k: Kind, megabytes: Int? = nil) throws {
        kind = k
        let megabytes = megabytes ?? (k == .fat32 ? 280 : 96)
        file = FileManager.default.temporaryDirectory.appendingPathComponent("latent-\(UUID().uuidString).img")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let h = try FileHandle(forWritingTo: file)
        try h.truncate(atOffset: UInt64(megabytes) << 20)
        try h.close()
        try format()
    }
    deinit { eject(); try? FileManager.default.removeItem(at: file) }

    @discardableResult static func run(_ tool: String, _ args: [String]) throws -> String {
        let p = Process(), o = Pipe(), e = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = o
        p.standardError = e
        try p.run()
        let d = o.fileHandleForReading.readDataToEndOfFile(), x = e.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw NSError(domain: tool, code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "\(args): " + String(decoding: x, as: UTF8.self)]) }
        return String(decoding: d, as: UTF8.self)
    }

    private func attach(mounted: Bool) throws {
        let o = try Self.run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-imagekey", "diskimage-class=CRawDiskImage"] + (mounted ? ["-mountrandom", FileManager.default.temporaryDirectory.path] : ["-nomount"]) + [file.path])
        let p = o.split(separator: "\n").first!.split(separator: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
        disk = String(p[0].dropFirst(5))
        if mounted { mount = URL(fileURLWithPath: p.last!) }
    }

    /// Formats it as a Mac does, which also blanks the first and last 2 MB.
    func format(mounted: Bool = true) throws {
        eject()
        try attach(mounted: false)
        let d = "/dev/r" + disk
        switch kind {
        case .fat32: try Self.run("/sbin/newfs_msdos", ["-F", "32", "-c", "8", "-v", "CARD", d])
        case .fat16: try Self.run("/sbin/newfs_msdos", ["-F", "16", "-v", "CARD", d])
        case .exfat: try Self.run("/sbin/newfs_exfat", ["-v", "CARD", d])
        }
        eject()
        if blank.isEmpty {
            let v = try Volume.find(Reader(CardSource(path: file.path)))[0]
            blank = try CardSource(path: file.path).read(0, Int(kind == .fat16 ? v.dataStart : v.offset(v.root + 1)))
        }
        if mounted { try attach(mounted: true) }
    }
    private var blank: [UInt8] = []

    /// What a camera's Format command does: new, empty lists, with everything else left where it was.
    func cameraFormat() throws {
        eject()
        let h = try FileHandle(forWritingTo: file)
        try h.write(contentsOf: Data(blank))
        try h.close()
    }

    func eject() {
        guard !disk.isEmpty else { return }
        for _ in 0..<10 { if (try? Self.run("/usr/bin/hdiutil", ["detach", disk])) != nil { break }; usleep(300_000) }
        disk = ""
    }

    func insert() throws { try attach(mounted: true) }

    func write(_ path: String, _ d: Data) throws {
        let u = mount.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try d.write(to: u)
    }
    func erase(_ path: String) throws { try FileManager.default.removeItem(at: mount.appendingPathComponent(path)) }

    func scan() throws -> ScanResult { try Scanner(CardSource(path: file.path)).run() }
}
