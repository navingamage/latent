// swift-tools-version: 6.0
import PackageDescription

// LatentCore is the whole recovery engine. It only ever reads from a card, has
// no third-party dependencies and no user interface, so everything it finds is
// testable with `swift test`. The Mac app in App/ is a view layer over it.
let package = Package(
    name: "Latent",
    platforms: [.macOS(.v14)],
    products: [.library(name: "LatentCore", targets: ["LatentCore"])],
    targets: [
        .target(name: "LatentCore"),
        .testTarget(name: "LatentCoreTests", dependencies: ["LatentCore"])
    ]
)
