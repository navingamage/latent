import AVFoundation
import AppKit
import ImageIO
import LatentCore
import UniformTypeIdentifiers

/// Makes small pictures of files that are still on the card.
final class Thumbnails {
    private let cache = NSCache<NSNumber, NSImage>()
    private var source: CardSource?
    private var flag = Flag()
    /// Two at a time. More would slow the card, and the scan with it.
    private let queue: OperationQueue = { let q = OperationQueue(); q.maxConcurrentOperationCount = 2; q.qualityOfService = .userInitiated; return q }()

    init() { cache.countLimit = 1500 }

    func start(_ s: CardSource) { stop(); source = s; flag = Flag() }
    func stop() { flag.set(); queue.cancelAllOperations(); cache.removeAllObjects(); source = nil }

    func ready(_ f: Found) -> NSImage? { cache.object(forKey: f.id as NSNumber) }

    func make(_ f: Found) async -> NSImage? {
        if let i = ready(f) { return i }
        guard let s = source else { return nil }
        let mine = flag, op = Flag()
        let c: CGImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { k in
                queue.addOperation { k.resume(returning: op.isSet || mine.isSet ? nil : Self.draw(f, s, 360)) }
            }
        } onCancel: { op.set() }
        guard let c, !mine.isSet else { return nil }
        let i = NSImage(cgImage: c, size: .zero)
        cache.setObject(i, forKey: f.id as NSNumber)
        return i
    }

    nonisolated static func draw(_ f: Found, _ s: CardSource, _ side: Int) -> CGImage? {
        if f.media == .video { return frame(f, s, side) }
        func image(_ d: Data, _ make: Bool) -> CGImage? {
            guard let i = CGImageSourceCreateWithData(d as CFData, nil) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(i, 0, [kCGImageSourceThumbnailMaxPixelSize: side, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true, (make ? kCGImageSourceCreateThumbnailFromImageAlways : kCGImageSourceCreateThumbnailFromImageIfAbsent): make] as CFDictionary)
        }
        // Most cameras keep a small picture near the start, which saves reading all of a large file.
        // A damaged one is drawn in full, because what is missing is what matters.
        if f.condition != .damaged, side <= 400, f.size > 1 << 20, let d = try? s.contents(of: f, most: 1 << 19), let t = image(d, false), max(t.width, t.height) >= 160 { return t }
        guard f.size < 300 << 20, let d = try? s.contents(of: f) else { return nil }
        return image(d, true)
    }

    private nonisolated static func frame(_ f: Found, _ s: CardSource, _ side: Int) -> CGImage? {
        let m = CardMovie(f, s), g = AVAssetImageGenerator(asset: m.asset)
        g.appliesPreferredTrackTransform = true
        g.maximumSize = CGSize(width: side, height: side)
        let done = DispatchSemaphore(value: 0), box = Box()
        g.generateCGImageAsynchronously(for: CMTime(seconds: 0.2, preferredTimescale: 600)) { i, _, _ in box.image = i; done.signal() }
        if done.wait(timeout: .now() + 8) == .timedOut { g.cancelAllCGImageGeneration() }
        return withExtendedLifetime(m) { box.image }
    }
    private nonisolated final class Box: @unchecked Sendable { var image: CGImage? }
}

/// Plays a recording straight from the card, without saving it first.
final class CardMovie: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    nonisolated let asset: AVURLAsset
    private nonisolated let file: Found
    private nonisolated let source: CardSource
    private nonisolated let queue = DispatchQueue(label: "card movie")

    nonisolated init(_ f: Found, _ s: CardSource) {
        file = f
        source = s
        asset = AVURLAsset(url: URL(string: "latent-card://file/\(f.id).\(f.ext)")!)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    nonisolated func resourceLoader(_ l: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource r: AVAssetResourceLoadingRequest) -> Bool {
        if let i = r.contentInformationRequest {
            i.contentType = (UTType(filenameExtension: file.ext) ?? .movie).identifier
            i.contentLength = file.size
            i.isByteRangeAccessSupported = true
        }
        if let d = r.dataRequest {
            var at = d.currentOffset
            let end = min(file.size, d.requestsAllDataToEndOfResource ? file.size : d.requestedOffset + Int64(d.requestedLength))
            while at < end, !r.isCancelled {
                guard let x = try? source.part(of: file, from: at, count: Int(min(end - at, 1 << 20))), !x.isEmpty else { r.finishLoading(with: RecoveryError.cardGone); return true }
                d.respond(with: x)
                at += Int64(x.count)
            }
        }
        if !r.isCancelled { r.finishLoading() }
        return true
    }
}
