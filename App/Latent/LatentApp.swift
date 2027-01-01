import LatentCore
import SwiftUI

@main struct LatentApp: App {
    @NSApplicationDelegateAdaptor private var delegate: Delegate
    /// True while the app's own tests run inside it.
    static let testing = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    private let model = Model()

    var body: some Scene {
        Window("Latent", id: "main") {
            if Self.testing { Color.clear } else { MainView(model: model) }
        }
        .defaultSize(width: 980, height: 680)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Scan a Card Copy…") { model.openImage() }.keyboardShortcut("o").disabled(model.stage != .choosing)
                Button("Save…") { model.save() }.keyboardShortcut("s").disabled(model.stage != .results || model.picked.isEmpty)
            }
            CommandGroup(replacing: .help) { Link("Latent Help", destination: URL(string: "https://github.com/navingamage/latent#readme")!) }
        }
    }

    final class Delegate: NSObject, NSApplicationDelegate {
        func applicationWillFinishLaunching(_ n: Notification) { if LatentApp.testing { NSApp.setActivationPolicy(.accessory) } }
        func applicationShouldTerminateAfterLastWindowClosed(_ a: NSApplication) -> Bool { !LatentApp.testing }
    }
}
