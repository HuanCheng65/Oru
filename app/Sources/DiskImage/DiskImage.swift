import AppKit

/// What a .dmg needs beyond the engine, which reads its file system like
/// any archive's: agreeing to its license, unlocking an encrypted one, and
/// mounting it, out of sight, for the window its maker designed and for
/// installing from it.
enum DiskImage {
    static func isDiskImage(_ url: URL) -> Bool { url.pathExtension.lowercased() == "dmg" }

    /// The system can mount it.
    static func isMountable(_ url: URL) -> Bool { isDiskImage(url) || url.pathExtension.lowercased() == "iso" }

    /// What Finder opens disk images with: it shows the license, asks for
    /// the password and puts the disk in Finder.
    static let mounter = URL(fileURLWithPath: "/System/Library/CoreServices/DiskImageMounter.app")

    /// An encrypted image names itself in its first bytes; nothing else in
    /// it can be read without the password.
    static func isEncrypted(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        // A read-only handle: closing it cannot lose anything.
        defer { try? handle.close() }
        return try handle.read(upToCount: 8) == Data("encrcdsa".utf8)
    }

    /// The first of `passwords` that unlocks an encrypted image. All are tried
    /// at once: the system takes two seconds to turn a wrong one down.
    static func fitting(_ url: URL, passwords: [String]) throws -> String? {
        let lock = NSLock()
        var results: [Int: Result<Bool, Error>] = [:]
        DispatchQueue.concurrentPerform(iterations: passwords.count) { i in
            let r = Result {
                let r = try diskutil(["image", "info", "--stdinpass", url.path], input: Data(passwords[i].utf8))
                if r.status == 0 { return true }
                if r.err.contains("Incorrect passphrase") { return false }
                throw EngineError(.other, "diskutil image info: \(r.err)")
            }
            lock.lock()
            results[i] = r
            lock.unlock()
        }
        for (i, password) in passwords.enumerated() where try results[i]!.get() { return password }
        return nil
    }

    fileprivate static func diskutil(_ arguments: [String], input: Data = Data()) throws -> (status: Int32, out: Data, err: String) {
        try run("/usr/sbin/diskutil", arguments, input: input)
    }

    /// Runs a tool of the system's with `input` on its standard input.
    static func run(_ tool: String, _ arguments: [String], input: Data = Data()) throws -> (status: Int32, out: Data, err: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        let (stdin, stdout, stderr) = (Pipe(), Pipe(), Pipe())
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = stderr
        try p.run()
        // One that quits without reading is an error here, not a signal that ends the app.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try stdin.fileHandleForWriting.write(contentsOf: input)
        try stdin.fileHandleForWriting.close()
        // Its error output is a line or two, which a pipe holds until read.
        let out = try stdout.fileHandleForReading.readToEnd() ?? Data()
        let err = try stderr.fileHandleForReading.readToEnd() ?? Data()
        p.waitUntilExit()
        return (p.terminationStatus, out, String(decoding: err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

extension ArchiveInfo {
    /// The file system of a CD or DVD, read from an .iso.
    var isDisc: Bool { format == "iso" || format == "udf" }
}

/// Opening waits for the user to agree to this.
struct LicenseNeeded: Error {
    let license: DiskLicense
    /// What unlocked the image, when it is encrypted.
    let password: String?
}

/// The system asked for the license to be agreed to, and it was not.
struct LicenseNotAgreed: Error {}

/// Something still uses a file on the image, so it stays.
struct ImageBusy: Error {
    /// The program, when the system says which.
    let holder: String?
}

/// A disk image the system has attached and mounted in a folder of this
/// app's, where neither Finder nor the desktop shows it. It is ejected once
/// nothing refers to it: the window's session, and for an encrypted image
/// the engine's handle, which reads its device.
final class AttachedImage: @unchecked Sendable {
    /// Where its files are.
    let volume: URL
    /// The partition holding its file system, as the engine reads it.
    let device: String
    /// Someone had it attached already (opened in Finder): it is used where
    /// it is, and left there.
    let borrowed: Bool
    private let item: Item
    private let lock = NSLock()
    private var ejected = false
    /// By path in the image: the lists ask again on every redraw.
    @MainActor private var icons: [String: NSImage] = [:]

    /// One attached image, as ejecting it needs it.
    private struct Item: Hashable {
        /// The whole disk: "disk8".
        let disk: String
        let folder: URL
    }

    /// The icon Finder shows for the item at `path`: an app's own, a link's
    /// target's.
    @MainActor func icon(at path: String) -> NSImage {
        if let known = icons[path] { return known }
        let icon = Icons.forFile(volume.appendingPathComponent(path))
        icons[path] = icon
        return icon
    }

    /// Attaches `url`. `agreed`: its license has been shown and agreed to;
    /// without that a licensed one throws `LicenseNotAgreed`.
    init(_ url: URL, password: String? = nil, agreed: Bool = false) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: TempFiles.root, withIntermediateDirectories: true)
        // The process is in the name for the next launch: see `ejectStale`.
        let folder = TempFiles.root.appendingPathComponent("\(Self.prefix)\(getpid())-\(UUID().uuidString.prefix(8))", isDirectory: true)
        var arguments = ["image", "attach", "--readOnly", "--nobrowse", "--plist", "--mountPoint", folder.path]
        var input = Data()
        if let password {
            arguments.append("--stdinpass")
            input += Data(password.utf8)
        }
        if agreed { input += Data((password == nil ? "Y\n" : "\nY\n").utf8) }
        let r = try DiskImage.diskutil(arguments + [url.path], input: input)
        guard r.status == 0 else {
            Self.remove(folder)
            // diskutil has one exit status for every failure and says which in words.
            if r.err.contains("Incorrect passphrase") { throw EngineError(.wrongPassword, r.err) }
            // Not agreed to: it has printed the license and called itself off.
            if !agreed, r.err.contains("canceled") { throw LicenseNotAgreed() }
            throw EngineError(.other, "diskutil image attach: \(r.err)")
        }
        // Its license comes before the list it prints.
        guard let start = r.out.range(of: Data("<?xml".utf8))?.lowerBound,
              let plist = try PropertyListSerialization.propertyList(from: r.out[start...], format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let whole = entities.first?["dev-entry"] as? String,
              let mounted = entities.first(where: { $0["mount-point"] != nil }),
              let mountPoint = mounted["mount-point"] as? String, let volumeDevice = mounted["dev-entry"] as? String else {
            throw EngineError(.other, "diskutil image attach listed no mounted volume: \(String(decoding: r.out, as: UTF8.self))")
        }
        // An APFS volume is on a disk of its own, made from the partition
        // that the engine reads.
        let partition = entities.first { $0["content-hint"] as? String == "Apple_APFS" }?["dev-entry"] as? String
        volume = URL(fileURLWithPath: mountPoint, isDirectory: true)
        device = "/dev/r" + (partition ?? volumeDevice)
        borrowed = Self.realPath(mountPoint) != Self.realPath(folder.path)
        item = Item(disk: whole, folder: folder)
        if borrowed {
            Self.remove(folder)
        } else {
            Self.registry.sync { _ = Self.attached.insert(item) }
        }
    }

    deinit {
        guard !borrowed, !ejected else { return }
        Self.ejectWhenFree(item)
    }

    /// Ejects it now; throws `ImageBusy` while something uses it.
    func eject() throws {
        precondition(!borrowed, "\(volume.path) was attached by someone else")
        lock.lock()
        defer { lock.unlock() }
        guard !ejected else { return }
        try Self.eject(item)
        ejected = true
    }

    // MARK: Ejecting

    /// Of the folders in `TempFiles.root` that images are mounted in.
    static let prefix = "mount-"
    private static let registry = DispatchQueue(label: "moe.rion.oru.images")
    private static var attached: Set<Item> = []

    private static func eject(_ item: Item) throws {
        try eject("/dev/" + item.disk)
        remove(item.folder)
        registry.sync { _ = attached.remove(item) }
    }

    private static func eject(_ disk: String) throws {
        let r = try DiskImage.diskutil(["eject", disk])
        guard r.status != 0 else { return }
        let said = [String(decoding: r.out, as: UTF8.self), r.err].joined(separator: "\n")
        // "Unmount was dissented by PID 123 (/usr/bin/tail)"
        guard let m = said.firstMatch(of: /PID (\d+) \(([^)]*)\)/), let pid = pid_t(m.1) else {
            throw said.contains("failed to") ? ImageBusy(holder: nil) as Error
                : EngineError(.other, "diskutil eject \(disk): \(said)")
        }
        throw ImageBusy(holder: NSRunningApplication(processIdentifier: pid)?.localizedName ?? (String(m.2) as NSString).lastPathComponent)
    }

    /// The window is gone but another app may still read from the image
    /// (Installer, a package on it): it is tried again until that is done.
    private static func ejectWhenFree(_ item: Item) {
        DispatchQueue.global(qos: .utility).async {
            // Ejected by someone else meanwhile: its number may now be another disk's.
            guard FileManager.default.fileExists(atPath: "/dev/" + item.disk), registry.sync(execute: { attached.contains(item) }) else {
                return registry.sync { _ = attached.remove(item) }
            }
            do {
                try eject(item)
            } catch is ImageBusy {
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { ejectWhenFree(item) }
            } catch {
                NSLog("Oru: could not eject %@: %@", item.disk, String(describing: error))
                registry.sync { _ = attached.remove(item) }
            }
        }
    }

    /// At quit, once the engine has let go of its devices: ejects what the
    /// windows had open. One another app keeps in use for longer than a
    /// moment is left attached.
    static func finish() {
        let deadline = Date().addingTimeInterval(3)
        for item in registry.sync(execute: { attached }) {
            while true {
                do {
                    try eject(item)
                } catch is ImageBusy where Date() < deadline {
                    usleep(100_000)
                    continue
                } catch {
                    NSLog("Oru: %@ is still attached: %@", item.disk, String(describing: error))
                }
                break
            }
        }
    }

    /// Ejects images of an earlier run that ended without doing so.
    static func ejectStale() {
        var list: UnsafeMutablePointer<statfs>?
        let count = getmntinfo(&list, MNT_NOWAIT)
        guard let list else { return NSLog("Oru: the mounted disks could not be read: %s", strerror(errno)) }
        let root = realPath(TempFiles.root.path) + "/" + prefix
        for i in 0..<Int(count) {
            var s = list[i]
            let path = withUnsafeBytes(of: &s.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard path.hasPrefix(root), let pid = pid_t(path.dropFirst(root.count).prefix { $0 != "-" }),
                  kill(pid, 0) != 0, errno == ESRCH else { continue }
            DispatchQueue.global(qos: .utility).async {
                do {
                    try eject(path)
                    remove(URL(fileURLWithPath: path))
                } catch {
                    NSLog("Oru: could not eject %@, left by an earlier run: %@", path, String(describing: error))
                }
            }
        }
    }

    /// The mount's folder, which the system usually removes with the mount.
    /// Only an empty one goes: never what an image still mounted there holds.
    private static func remove(_ folder: URL) {
        // The system marks the folder when it unmounts from it itself.
        unlink(folder.appendingPathComponent(".autodiskmounted").path)
        if rmdir(folder.path) != 0, errno != ENOENT {
            NSLog("Oru: could not remove %@: %s", folder.path, strerror(errno))
        }
    }

    private static func realPath(_ path: String) -> String {
        guard let p = realpath(path, nil) else { return path }
        defer { free(p) }
        return String(cString: p)
    }
}

/// What a window knows of the disk image it shows, besides its files.
struct OpenedDisk {
    /// Mounted. Nil when only extracting, which needs no mount, or when
    /// mounting failed (`failure`): its files can be read all the same.
    let image: AttachedImage?
    let failure: String?
    let layout: DiskLayout?
    /// The apps and installer packages at its top.
    let apps: [DiskApp]
    let packages: [URL]

    /// Not mounted.
    init(failure: String? = nil) {
        image = nil
        self.failure = failure
        layout = nil
        apps = []
        packages = []
    }

    init(_ image: AttachedImage) throws {
        self.image = image
        failure = nil
        let items = try FileManager.default.contentsOfDirectory(at: image.volume, includingPropertiesForKeys: [.isSymbolicLinkKey],
                                                                 options: .skipsHiddenFiles)
            .filter { try $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true }
        apps = items.filter { $0.pathExtension.lowercased() == "app" }.map(DiskApp.init)
        packages = items.filter { ["pkg", "mpkg"].contains($0.pathExtension.lowercased()) }
        do {
            layout = try DiskLayout.read(image.volume)
        } catch {
            // The files are all there in the other views; only the
            // designed window is lost.
            NSLog("Oru: the window of %@ could not be read: %@", image.volume.path, String(describing: error))
            layout = nil
        }
    }
}
