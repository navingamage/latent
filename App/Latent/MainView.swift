import AVKit
import LatentCore
import SwiftUI

struct MainView: View {
    @Bindable var model: Model
    var body: some View {
        Group {
            switch model.stage {
            case .choosing: ChooseView(model: model)
            case .scanning, .results: ResultsView(model: model)
            }
        }
        .frame(minWidth: 720, minHeight: 500)
        .navigationTitle(model.stage == .choosing ? "Latent" : model.title)
        .alert(model.notice?.title ?? "", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } }), presenting: model.notice) { n in
            if !n.reveal.isEmpty { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(n.reveal) } }
            Button(n.reveal.isEmpty ? "OK" : "Done", role: .cancel) {}
        } message: { Text($0.message) }
        .alert("\(model.busyCard?.card.name ?? "The card") is in use", isPresented: Binding(get: { model.busyCard != nil }, set: { if !$0 { model.busyCard = nil } }), presenting: model.busyCard) { b in
            Button("Try Again") { Task { await model.scan(b.card) } }
            Button("Scan Anyway") { Task { await model.scan(b.card, anyway: true) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("Close any app that has files from the card open, then try again. If you scan anyway, this Mac could write to the card in the meantime and overwrite a lost photo.") }
        .sheet(isPresented: Binding(get: { model.job != nil }, set: { _ in })) { JobView(model: model) }
        .sheet(item: $model.preview) { PreviewView(model: model, file: $0) }
    }
}

// MARK: Choosing a card

struct ChooseView: View {
    let model: Model
    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                VStack(spacing: 8) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 88, height: 88).accessibilityHidden(true)
                    Text("Get lost photos and videos back").font(.largeTitle.bold()).multilineTextAlignment(.center)
                    Text("Put in the camera card, and stop taking pictures with it. New ones can replace the ones you lost.").foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                VStack(spacing: 10) {
                    if model.cards.list.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "sdcard").font(.system(size: 30)).foregroundStyle(.secondary)
                            Text("No card found").font(.headline)
                            Text("Put a card in your Mac or a card reader. It appears here by itself.").foregroundStyle(.secondary).multilineTextAlignment(.center)
                        }.frame(maxWidth: .infinity).padding(28).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
                    }
                    ForEach(model.cards.list) { CardRow(model: model, card: $0) }
                }
                VStack(spacing: 10) {
                    Label("Latent only reads the card. It never changes anything on it.", systemImage: "lock").foregroundStyle(.secondary)
                    if !model.cards.list.isEmpty { Text("Your Mac asks for your password first, because reading a whole card needs an administrator. Latent never sees it.").font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center) }
                    Button("Scan a Card Copy…") { model.openImage() }
                    Text("This version is for camera cards and USB sticks, and looks for photos and videos only.").font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 560).padding(32).frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center)
        .disabled(model.opening)
        .overlay { if model.opening { ProgressView("Opening the card").padding(24).background(.regularMaterial, in: .rect(cornerRadius: 12)) } }
    }
}

private struct CardRow: View {
    let model: Model, card: Card
    private func report(_ why: String?, _ title: String) { if let why { model.notice = .init(title: title, message: why) } }
    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: card.isSD ? "sdcard.fill" : "externaldrive.fill").font(.title).foregroundStyle(.tint).frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(card.name).font(.headline)
                Text(ByteCountFormatter.string(fromByteCount: card.size, countStyle: .file)).foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                Button("Copy the Whole Card to a File…") { Task { await model.copy(card) } }
                Divider()
                if !card.isMounted { Button("Show on the Desktop Again") { Task { report(await model.cards.mount(card), "The card could not be shown") } } }
                Button("Eject") { Task { report(await model.cards.eject(card), "The card could not be ejected") } }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("More for \(card.name)").help("Copy a failing card first, or eject it")
            Button("Find Lost Photos") { Task { await model.scan(card) } }.buttonStyle(.borderedProminent).controlSize(.large)
        }
        .padding(14).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
    }
}

// MARK: Results

struct ResultsView: View {
    @Bindable var model: Model
    private var busy: Bool { model.stage == .scanning }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.shown.isEmpty { empty } else { grid }
            Divider()
            footer
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { model.leave() } label: { Label("Cards", systemImage: "chevron.left") }.help("Back to the list of cards")
                Spacer()
                Picker("Show", selection: $model.kind) { ForEach(Model.Kind.allCases, id: \.self) { Text($0.rawValue) } }.pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                Menu {
                    Toggle("Damaged (\(model.count { $0.condition == .damaged }))", isOn: $model.showDamaged)
                    Toggle("Tiny pictures (\(model.count(Model.isSmall)))", isOn: $model.showSmall)
                    Toggle("Still on the card (\(model.count { $0.origin == .onCard }))", isOn: $model.showOnCard)
                } label: { Label("Include", systemImage: "line.3.horizontal.decrease.circle") }.fixedSize()
            }
            if busy {
                HStack {
                    ProgressView(value: model.progress).accessibilityLabel("Scan progress")
                    Text(model.timeLeft.isEmpty ? "Looking through the card" : model.timeLeft).foregroundStyle(.secondary).monospacedDigit().fixedSize()
                    Button("Stop") { model.stopScan() }
                }
            } else if let r = model.result { Text(summary(r)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }.padding(14)
    }

    private func summary(_ r: ScanResult) -> String {
        let p = model.lost.count { $0.media == .photo && !Model.isSmall($0) }, v = model.lost.count { $0.media == .video }, bad = model.lost.count { $0.condition == .damaged && !Model.isSmall($0) }
        var s = p + v == 0 ? "No lost photos or videos turned up." : "Found " + [p > 0 ? "\(p) lost \(p == 1 ? "photo" : "photos")" : nil, v > 0 ? "\(v) lost \(v == 1 ? "video" : "videos")" : nil].compactMap { $0 }.joined(separator: " and ") + "."
        if bad > 0 { s += " \(bad) \(bad == 1 ? "is" : "are") damaged." }
        if r.overwritten > 0 { s += " \(r.overwritten) more \(r.overwritten == 1 ? "was" : "were") erased, and something newer has taken \(r.overwritten == 1 ? "its" : "their") place." }
        if r.stoppedEarly { s += " You stopped the scan early, so there may be more." }
        if r.unreadable > 0 { s += " \(ByteCountFormatter.string(fromByteCount: r.unreadable, countStyle: .file)) of the card could not be read. Copy the card to a file before it gets worse." }
        return s
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Spacer()
            if busy { ProgressView(); Text("Nothing yet. Photos appear here as they turn up.").foregroundStyle(.secondary) } else {
                Image(systemName: "photo.badge.exclamationmark").font(.system(size: 36)).foregroundStyle(.secondary)
                Text(model.files.isEmpty ? "No photos or videos were found" : "Nothing to show with these choices").font(.title3.bold())
                Text(model.files.isEmpty ? "The card may have been fully erased, which some cameras call a low-level format. Check that this is the right card, and look in Recently Deleted in Photos and in your backups." : "Use Include, or the All, Photos and Videos buttons, to see the rest.").foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 440)
            }
            Spacer()
        }.frame(maxWidth: .infinity).padding()
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 220), spacing: 14)], alignment: .leading, spacing: 14, pinnedViews: .sectionHeaders) {
                ForEach(model.groups, id: \.name) { g in
                    Section {
                        ForEach(g.files) { Tile(model: model, file: $0) }
                    } header: {
                        let all = g.files.allSatisfy { model.chosen.contains($0.id) }
                        HStack {
                            Text(g.name).font(.headline).lineLimit(1).truncationMode(.middle)
                            Text("\(g.files.count)").foregroundStyle(.secondary)
                            Spacer()
                            Button(all ? "Select None" : "Select All") { if all { model.chosen.subtract(g.files.map(\.id)) } else { model.chosen.formUnion(g.files.map(\.id)) } }.buttonStyle(.link)
                        }.padding(.vertical, 6).padding(.horizontal, 2).background(.background)
                    }
                }
            }.padding(14)
        }
    }

    private var footer: some View {
        HStack {
            let p = model.picked
            Text(p.isEmpty ? "Nothing selected" : "\(p.count) selected, \(ByteCountFormatter.string(fromByteCount: p.reduce(0) { $0 + $1.size }, countStyle: .file))").foregroundStyle(.secondary)
            Spacer()
            if busy { Text("You can save when the scan ends, or stop it now.").foregroundStyle(.secondary) }
            Button("Save \(p.count) \(p.count == 1 ? "File" : "Files")…") { model.save() }.buttonStyle(.borderedProminent).controlSize(.large).disabled(busy || p.isEmpty)
        }.padding(14)
    }
}

struct Tile: View {
    let model: Model, file: Found
    @State private var image: NSImage?
    @State private var tried = false
    private var on: Bool { model.chosen.contains(file.id) }
    private func toggle() { if on { model.chosen.remove(file.id) } else { model.chosen.insert(file.id) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { model.preview = file } label: {
                ZStack {
                    Rectangle().fill(.quaternary.opacity(0.6))
                    if let image { Image(nsImage: image).resizable().scaledToFit() } else if tried { Image(systemName: file.media == .photo ? "photo" : "film").font(.title).foregroundStyle(.secondary) } else { ProgressView().controlSize(.small) }
                    if file.media == .video, image != nil { Image(systemName: "play.circle.fill").font(.largeTitle).foregroundStyle(.white, .black.opacity(0.45)) }
                }
                .frame(height: 120).clipShape(.rect(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator), lineWidth: on ? 3 : 1) }
                .contentShape(.rect)
            }
            .buttonStyle(.plain).accessibilityLabel("Preview \(file.name)")
            .overlay(alignment: .topTrailing) {
                Button(action: toggle) { Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.title2).foregroundStyle(.white, on ? AnyShapeStyle(.tint) : AnyShapeStyle(.black.opacity(0.35))).background(.black.opacity(on ? 0 : 0.25), in: .circle).padding(6) }
                    .buttonStyle(.plain).accessibilityLabel(on ? "Leave out \(file.name)" : "Select \(file.name)")
            }
            Text(file.name).lineLimit(1).truncationMode(.middle).help(file.name)
            HStack(spacing: 4) {
                Text(ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)).foregroundStyle(.secondary)
                if file.condition == .damaged { Label("Damaged", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) } else if file.origin == .onCard { Text("On the card").foregroundStyle(.secondary) } else if file.origin == .trash { Text("In the Trash").foregroundStyle(.secondary) }
            }.font(.caption)
        }
        .task(id: file.id) { image = await model.thumbnails.make(file); if !Task.isCancelled { tried = true } }
    }
}

// MARK: One file

struct PreviewView: View {
    let model: Model, file: Found
    @State private var image: NSImage?
    @State private var movie: CardMovie?
    @State private var player: AVPlayer?
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss
    private var on: Bool { model.chosen.contains(file.id) }
    private var order: [Found] { model.groups.flatMap(\.files) }
    private func step(_ by: Int) { let o = order; if let i = o.firstIndex(where: { $0.id == file.id }), o.indices.contains(i + by) { model.preview = o[i + by] } }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Color.black
                if let player { MoviePlayer(player: player) } else if let image { Image(nsImage: image).resizable().scaledToFit() } else if failed {
                    VStack(spacing: 8) { Image(systemName: "eye.slash").font(.largeTitle); Text("This file cannot be shown here").font(.headline); Text("It can still be saved. Another app may open it.") }.foregroundStyle(.white)
                } else { ProgressView().colorScheme(.dark) }
            }.frame(minWidth: 680, minHeight: 420)
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(file.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(facts).foregroundStyle(.secondary)
                    Text(verdict).foregroundStyle(file.condition == .damaged ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                }
                Spacer()
                Button { step(-1) } label: { Image(systemName: "chevron.left") }.keyboardShortcut(.leftArrow, modifiers: []).accessibilityLabel("Previous").disabled(order.first?.id == file.id)
                Button { step(1) } label: { Image(systemName: "chevron.right") }.keyboardShortcut(.rightArrow, modifiers: []).accessibilityLabel("Next").disabled(order.last?.id == file.id)
                Toggle("Save this one", isOn: Binding(get: { on }, set: { if $0 { model.chosen.insert(file.id) } else { model.chosen.remove(file.id) } })).fixedSize()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }.padding(14)
        }
        .onExitCommand { dismiss() }
        .task(id: file.id) { await load() }
        .onDisappear { player?.pause() }
    }

    private var facts: String {
        [file.width > 0 ? "\(file.width) × \(file.height)" : nil, ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file), file.date?.formatted(date: .abbreviated, time: .shortened)].compactMap { $0 }.joined(separator: ", ")
    }
    private var verdict: String {
        switch file.condition {
        case .whole: "Complete. Every part of it was checked."
        case .likely: file.origin == .onCard ? "Still on the card." : "It looks complete, but this format cannot be checked all the way through."
        case .damaged: "Damaged. Part of it is missing or was overwritten."
        }
    }

    private func load() async {
        player?.pause()
        player = nil
        movie = nil
        image = nil
        failed = false
        guard let s = model.source else { return }
        let f = file
        if f.media == .video {
            let m = CardMovie(f, s)
            guard (try? await m.asset.load(.isPlayable)) == true else { if !Task.isCancelled { failed = true }; return }
            if Task.isCancelled { return }
            movie = m
            player = AVPlayer(playerItem: AVPlayerItem(asset: m.asset))
            return
        }
        let c = await onOwnThread { Thumbnails.draw(f, s, 2400) }
        if Task.isCancelled { return }
        if let c { image = NSImage(cgImage: c, size: .zero) } else { failed = true }
    }
}

/// SwiftUI's own VideoPlayer crashes on some systems when it is first shown, so this uses AppKit's.
private struct MoviePlayer: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView { let v = AVPlayerView(); v.controlsStyle = .inline; v.player = player; return v }
    func updateNSView(_ v: AVPlayerView, context: Context) { if v.player !== player { v.player = player } }
}

private struct JobView: View {
    let model: Model
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.job?.title ?? "").font(.headline)
            ProgressView(value: min(1, model.job?.done ?? 0))
            HStack { Text(model.job?.detail ?? "").foregroundStyle(.secondary).monospacedDigit(); Spacer(); Button("Stop", role: .cancel) { model.job?.stop.set() }.keyboardShortcut(.cancelAction) }
        }.padding(20).frame(width: 380)
    }
}
