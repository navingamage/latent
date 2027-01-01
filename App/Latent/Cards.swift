import AppKit
import DiskArbitration
import LatentCore
import Security

/// A card or stick that is plugged in.
struct Card: Identifiable, Equatable {
    /// Such as "disk4".
    var id: String
    var name: String
    var size: Int64
    var isMounted: Bool
    var isSD: Bool
}

/// Watches what is plugged in, and opens a card for reading.
@Observable final class Cards {
    private(set) var list: [Card] = []
    @ObservationIgnored private let session = DASessionCreate(nil)!
    /// Disk images count as cards only while testing.
    @ObservationIgnored private let images = UserDefaults.standard.bool(forKey: "showDiskImages")

    init() {
        DASessionSetDispatchQueue(session, .main)
        // macOS can still call after this object is gone, so it is given something that outlives it.
        let me = Unmanaged.passRetained(Watcher(self)).toOpaque()
        let changed: @convention(c) (DADisk, UnsafeMutableRawPointer?) -> Void = { _, me in
            let w = Unmanaged<Watcher>.fromOpaque(me!).takeUnretainedValue()
            MainActor.assumeIsolated { w.cards?.refresh() }
        }
        DARegisterDiskAppearedCallback(session, nil, changed, me)
        DARegisterDiskDisappearedCallback(session, nil, changed, me)
        DARegisterDiskDescriptionChangedCallback(session, nil, [kDADiskDescriptionVolumePathKey] as CFArray, { _, _, me in
            let w = Unmanaged<Watcher>.fromOpaque(me!).takeUnretainedValue()
            MainActor.assumeIsolated { w.cards?.refresh() }
        }, me)
        refresh()
    }

    private nonisolated final class Watcher: @unchecked Sendable { weak var cards: Cards?; init(_ c: Cards) { cards = c } }

    func refresh() {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? []).filter { $0.range(of: #"^disk\d+(s\d+)?$"#, options: .regularExpression) != nil }
        let all = names.reduce(into: [String: [String: Any]]()) { out, n in
            if let d = DADiskCreateFromBSDName(nil, session, n), let x = DADiskCopyDescription(d) as? [String: Any] { out[n] = x }
        }
        func get<T>(_ d: [String: Any], _ k: CFString) -> T? { d[k as String] as? T }
        list = all.compactMap { n, d -> Card? in
            guard get(d, kDADiskDescriptionMediaWholeKey) == true, let size: Int64 = get(d, kDADiskDescriptionMediaSizeKey), size > 0 else { return nil }
            let bus: String = get(d, kDADiskDescriptionDeviceProtocolKey) ?? "", virtual = bus == "Virtual Interface" || bus == "Disk Image"
            let outside = get(d, kDADiskDescriptionDeviceInternalKey) == false || get(d, kDADiskDescriptionMediaRemovableKey) == true
            guard virtual ? images : outside else { return nil }
            let parts = all.filter { $0.key == n || $0.key.hasPrefix(n + "s") }.values
            let kinds = parts.compactMap { get($0, kDADiskDescriptionVolumeKindKey) as String? }, contents = parts.compactMap { get($0, kDADiskDescriptionMediaContentKey) as String? }
            // A drive in Apple's own formats is not a camera card.
            guard !kinds.contains(where: { !["msdos", "exfat"].contains($0) }), !contents.contains(where: Self.isOther) else { return nil }
            let label = parts.compactMap { get($0, kDADiskDescriptionVolumeNameKey) as String? }.first { !$0.isEmpty && $0 != "EFI" }
            let sd = bus == "Secure Digital" || (get(d, kDADiskDescriptionDeviceModelKey) as String? ?? "").localizedCaseInsensitiveContains("SD")
            return Card(id: n, name: label ?? (sd ? "SD card" : "Unnamed card"), size: size, isMounted: parts.contains { (get($0, kDADiskDescriptionVolumePathKey) as URL?) != nil }, isSD: sd)
        }.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    /// Partition types, by name or number, that belong to APFS, Mac OS Extended, RAID, Core Storage, and Linux.
    static func isOther(_ content: String) -> Bool {
        content.hasPrefix("Apple_") && content != "Apple_partition_scheme" || content.hasPrefix("Linux") || ["7C3457EF", "EF57347C", "48465300", "53746F72", "52414944", "426F6F74", "0FC63DAF"].contains { content.uppercased().hasPrefix($0 + "-") }
    }

    /// Takes a card off the desktop, so that nothing on this Mac writes to it during a scan. Returns why not, if it could not.
    func unmount(_ c: Card) async -> String? { await change(c) { DADiskUnmount($0, DADiskUnmountOptions(kDADiskUnmountOptionWhole), $1, $2) } }
    func mount(_ c: Card) async -> String? { await change(c) { DADiskMountWithArguments($0, nil, DADiskMountOptions(kDADiskMountOptionWhole), $1, $2, nil) } }
    func eject(_ c: Card) async -> String? {
        if let why = await unmount(c) { return why }
        return await change(c) { DADiskEject($0, DADiskEjectOptions(kDADiskEjectOptionDefault), $1, $2) }
    }

    private final class Reply { let c: CheckedContinuation<String?, Never>; init(_ c: CheckedContinuation<String?, Never>) { self.c = c } }
    private func change(_ c: Card, _ act: (DADisk, @escaping DADiskUnmountCallback, UnsafeMutableRawPointer) -> Void) async -> String? {
        guard let d = DADiskCreateFromBSDName(nil, session, c.id) else { return "The card is not there any more." }
        return await withCheckedContinuation { k in
            act(d, { _, no, p in
                let r = Unmanaged<Reply>.fromOpaque(p!).takeRetainedValue()
                r.c.resume(returning: no.map { (DADissenterGetStatusString($0) as String?) ?? "Something on this Mac is still using it." })
            }, Unmanaged.passRetained(Reply(k)).toOpaque())
        }
    }

    // MARK: Opening

    /// Opens a card for reading. macOS asks for an administrator's password, and hands back a descriptor that can only read.
    nonisolated static func open(_ id: String) throws -> CardSource {
        let path = "/dev/r" + id
        let fd = Darwin.open(path, O_RDONLY)
        if fd >= 0 { return try CardSource(descriptor: fd) }
        guard errno == EACCES || errno == EPERM else { throw RecoveryError.cannotOpen(String(cString: strerror(errno))) }
        return try CardSource(descriptor: authorized(path))
    }

    private nonisolated static func authorized(_ path: String) throws -> Int32 {
        var ref: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &ref) == errAuthorizationSuccess, let ref else { throw RecoveryError.cannotOpen("macOS did not allow it.") }
        defer { AuthorizationFree(ref, [.destroyRights]) }
        let right = "sys.openfile.readonly." + path, prompt = "Latent needs to read the card directly to find lost photos. It cannot change anything on it."
        let st = right.withCString { r in
            prompt.withCString { p in
                "prompt".withCString { k in
                    var item = AuthorizationItem(name: r, valueLength: 0, value: nil, flags: 0)
                    var note = AuthorizationItem(name: k, valueLength: strlen(p), value: UnsafeMutableRawPointer(mutating: p), flags: 0)
                    return withUnsafeMutablePointer(to: &item) { i in
                        withUnsafeMutablePointer(to: &note) { n in
                            var rights = AuthorizationRights(count: 1, items: i), env = AuthorizationEnvironment(count: 1, items: n)
                            return AuthorizationCopyRights(ref, &rights, &env, [.interactionAllowed, .extendRights, .preAuthorize], nil)
                        }
                    }
                }
            }
        }
        if st == errAuthorizationCanceled { throw RecoveryError.cancelled }
        guard st == errAuthorizationSuccess else { throw RecoveryError.cannotOpen("macOS did not allow it.") }
        var form = AuthorizationExternalForm()
        guard AuthorizationMakeExternalForm(ref, &form) == errAuthorizationSuccess else { throw RecoveryError.cannotOpen("macOS did not allow it.") }

        var pair: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw RecoveryError.cannotOpen(String(cString: strerror(errno))) }
        let p = Process(), input = Pipe(), errors = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/libexec/authopen")
        p.arguments = ["-stdoutpipe", "-extauth", path]
        p.standardInput = input
        p.standardOutput = FileHandle(fileDescriptor: pair[1], closeOnDealloc: false)
        p.standardError = errors
        defer { close(pair[0]) }
        do { try p.run() } catch { close(pair[1]); throw RecoveryError.cannotOpen(error.localizedDescription) }
        close(pair[1])
        try? input.fileHandleForWriting.write(contentsOf: withUnsafeBytes(of: &form) { Data($0) })
        try? input.fileHandleForWriting.close()
        let fd = receive(pair[0])
        p.waitUntilExit()
        if fd >= 0 { return fd }
        let why = String(decoding: errors.fileHandleForReading.availableData, as: UTF8.self)
        throw RecoveryError.cannotOpen(why.contains("not permitted") ? "Allow Latent under Privacy & Security, Files and Folders, Removable Volumes in System Settings, then try again." : "macOS did not hand it over.")
    }

    /// Takes a descriptor sent over a socket. The layout is that of `cmsghdr`, whose macros Swift cannot use.
    nonisolated static func receive(_ s: Int32) -> Int32 {
        var byte: [UInt8] = [0], control = [UInt32](repeating: 0, count: 8)
        return byte.withUnsafeMutableBytes { b in
            control.withUnsafeMutableBytes { c in
                var io = iovec(iov_base: b.baseAddress, iov_len: 1)
                return withUnsafeMutablePointer(to: &io) { v in
                    var m = msghdr(msg_name: nil, msg_namelen: 0, msg_iov: v, msg_iovlen: 1, msg_control: c.baseAddress, msg_controllen: socklen_t(c.count), msg_flags: 0)
                    var n = recvmsg(s, &m, 0)
                    while n < 0, errno == EINTR { n = recvmsg(s, &m, 0) }
                    guard n >= 0, m.msg_controllen >= 16, c.load(fromByteOffset: 4, as: Int32.self) == SOL_SOCKET, c.load(fromByteOffset: 8, as: Int32.self) == SCM_RIGHTS else { return -1 }
                    return c.load(fromByteOffset: 12, as: Int32.self)
                }
            }
        }
    }
}
