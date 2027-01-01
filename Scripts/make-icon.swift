// Draws the app icon: a photo coming up out of the dark, as on paper in a developing tray.
// Run from the project folder: swift Scripts/make-icon.swift
import AppKit

let set = "App/Latent/Assets.xcassets/AppIcon.appiconset"
try FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
func draw(_ px: Int) -> Data {
    let c = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
    func color(_ h: UInt32, _ a: CGFloat = 1) -> CGColor { CGColor(srgbRed: CGFloat(h >> 16 & 255) / 255, green: CGFloat(h >> 8 & 255) / 255, blue: CGFloat(h & 255) / 255, alpha: a) }
    func fade(_ a: CGColor, _ b: CGColor, _ p: CGPoint, _ q: CGPoint) { c.drawLinearGradient(CGGradient(colorsSpace: nil, colors: [a, b] as CFArray, locations: [0, 1])!, start: p, end: q, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]) }
    c.addPath(CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 186, cornerHeight: 186, transform: nil)); c.clip()
    fade(color(0x8E1F1A), color(0x2A0808), CGPoint(x: 300, y: 924), CGPoint(x: 700, y: 100)) // darkroom light
    c.translateBy(x: 512, y: 512); c.rotate(by: -0.1); c.translateBy(x: -512, y: -512)
    let paper = CGRect(x: 262, y: 232, width: 500, height: 560)
    c.saveGState(); c.setShadow(offset: CGSize(width: 0, height: -18), blur: 50, color: color(0, 0.6)); c.setFillColor(color(0xFFF6EA)); c.fill(paper); c.restoreGState()
    let pic = CGRect(x: 300, y: 340, width: 424, height: 414)
    c.saveGState(); c.clip(to: pic)
    fade(color(0xFFC46B), color(0xE8604C), CGPoint(x: 512, y: 754), CGPoint(x: 512, y: 470))
    c.setFillColor(color(0xFFF3D6)); c.fillEllipse(in: CGRect(x: 556, y: 590, width: 92, height: 92))
    c.setFillColor(color(0x7A2E4D)); c.move(to: CGPoint(x: 280, y: 440)); c.addLine(to: CGPoint(x: 440, y: 630)); c.addLine(to: CGPoint(x: 620, y: 420)); c.addLine(to: CGPoint(x: 280, y: 330)); c.fillPath()
    c.setFillColor(color(0x4A1B3A)); c.move(to: CGPoint(x: 420, y: 330)); c.addLine(to: CGPoint(x: 600, y: 540)); c.addLine(to: CGPoint(x: 760, y: 360)); c.addLine(to: CGPoint(x: 760, y: 320)); c.fillPath()
    // The left side has not come up yet.
    fade(color(0xFFF6EA, 0.96), color(0xFFF6EA, 0), CGPoint(x: 310, y: 400), CGPoint(x: 560, y: 560))
    c.restoreGState()
    return NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
}
var images: [[String: String]] = []
for s in [16, 32, 128, 256, 512] { for k in [1, 2] {
    let n = "icon-\(s)@\(k)x.png"
    try draw(s * k).write(to: URL(fileURLWithPath: "\(set)/\(n)"))
    images.append(["filename": n, "idiom": "mac", "scale": "\(k)x", "size": "\(s)x\(s)"])
} }
let info: [String: Any] = ["images": images, "info": ["author": "xcode", "version": 1]]
try JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]).write(to: URL(fileURLWithPath: "\(set)/Contents.json"))
