import AppKit
import Security

/// An app on a disk image or extracted from an archive, or its installed copy.
struct DiskApp: Hashable {
    let url: URL
    /// As Finder shows it.
    let name: String
    let version: String?

    init(_ url: URL) {
        self.url = url
        let shown = FileManager.default.displayName(atPath: url.path)
        name = shown.hasSuffix(".app") ? String(shown.dropLast(4)) : shown
        // Read from the file each time: Bundle keeps what an app replaced
        // since was.
        let plist = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
        version = plist?["CFBundleShortVersionString"] as? String
    }

    /// The folder apps are installed in.
    static let folder: URL = {
        #if DEBUG
        // The snapshot harness installs into a folder of its own.
        if let path = ProcessInfo.processInfo.environment["PZ_APPLICATIONS"] { return URL(fileURLWithPath: path, isDirectory: true) }
        #endif
        return URL(fileURLWithPath: "/Applications", isDirectory: true)
    }()

    /// Where installing puts it.
    var target: URL { Self.folder.appendingPathComponent(url.lastPathComponent, isDirectory: true) }

    /// What installing would replace.
    var installed: DiskApp? { Self.installed(url.lastPathComponent) }

    /// The installed app of this file name.
    static func installed(_ name: String) -> DiskApp? {
        let place = folder.appendingPathComponent(name, isDirectory: true)
        return Placement.exists(place) ? DiskApp(place) : nil
    }

    /// The installed copy, running.
    var running: NSRunningApplication? {
        let path = target.resolvingSymlinksInPath().path
        return NSWorkspace.shared.runningApplications.first { $0.bundleURL?.resolvingSymlinksInPath().path == path }
    }

    /// The installed copy cannot be replaced, or the folder written to,
    /// without an administrator (one installed by a package, say).
    var needsAdministrator: Bool {
        access(Self.folder.path, W_OK) != 0 || (Placement.exists(target) && access(target.path, W_OK) != 0)
    }
}

/// What an app's signature says of who made it, and whether it is as they made it.
enum CodeSignature: Equatable {
    case notarized
    case developerID
    /// Signed otherwise: by Apple, or for the App Store.
    case valid
    /// No signature, or one that names no one.
    case unsigned
    /// The app is not what was signed.
    case invalid

    /// Reads the whole app: seconds for a large one.
    static func check(_ app: URL) throws -> CodeSignature {
        var code: SecStaticCode?
        let made = SecStaticCodeCreateWithPath(app as CFURL, [], &code)
        guard made == errSecSuccess, let code else {
            throw EngineError(.other, "no code at \(app.path): \(message(made))")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
        let status = SecStaticCodeCheckValidity(code, flags, nil)
        if status == errSecCSUnsigned { return .unsigned }
        guard status == errSecSuccess else {
            NSLog("Oru: the signature of %@ is not valid: %@", app.path, message(status))
            return .invalid
        }
        func meets(_ text: String) throws -> Bool {
            var requirement: SecRequirement?
            let r = SecRequirementCreateWithString(text as CFString, [], &requirement)
            guard r == errSecSuccess, let requirement else { throw EngineError(.other, "requirement \(text): \(message(r))") }
            return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
        }
        // Developer ID's own certificate extensions, as Gatekeeper requires them.
        if try meets("anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13]") {
            return try meets("notarized") ? .notarized : .developerID
        }
        return try meets("anchor apple generic") ? .valid : .unsigned
    }

    private static func message(_ status: OSStatus) -> String {
        SecCopyErrorMessageString(status, nil).map { $0 as String } ?? "OSStatus \(status)"
    }
}

/// Copies an app beside where it goes, then puts it there in one step: the
/// installed copy is whole at every moment, the old one or the new one.
final class AppInstall: @unchecked Sendable {
    private let app: DiskApp
    private let onProgress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var cancelled = false
    private var finished = false
    private var total: UInt64 = 0
    private var copied: UInt64 = 0
    private var reported = 0.0

    init(_ app: DiskApp, onProgress: @escaping @Sendable (Double) -> Void) {
        self.app = app
        self.onProgress = onProgress
    }

    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
    var isFinished: Bool { lock.withLock { finished } }

    /// What it writes, for the free space it needs.
    func size() throws -> UInt64 {
        var failure: Error?
        guard let files = FileManager.default.enumerator(at: app.url, includingPropertiesForKeys: [.fileSizeKey], options: [], errorHandler: {
            failure = $1
            return false
        }) else { throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: app.url.path]) }
        var sum: UInt64 = 0
        for case let file as URL in files { sum += UInt64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        if let failure { throw failure }
        total = sum
        return sum
    }

    /// Throws `CancellationError` when cancelled, leaving nothing behind.
    func run() throws {
        defer { lock.withLock { finished = true } }
        let target = app.target
        // Copied as the user even when an administrator puts it in place:
        // in a temporary folder when theirs cannot take it.
        let writable = access(DiskApp.folder.path, W_OK) == 0
        let staged = (writable ? DiskApp.folder : TempFiles.newFolder())
            .appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString.prefix(8)).installing", isDirectory: true)
        defer { if !writable { Placement.discard(staged.deletingLastPathComponent()) } }
        do {
            try copy(to: staged)
            try markAsPlaced(staged)
            if isCancelled { throw CancellationError() }
            if app.needsAdministrator {
                try placeAsAdministrator(staged)
            } else if Placement.exists(target) {
                _ = try FileManager.default.replaceItemAt(target, withItemAt: staged, options: .usingNewMetadataOnly)
            } else {
                try FileManager.default.moveItem(at: staged, to: target)
            }
        } catch {
            Placement.discard(staged)
            throw error
        }
        // Known to the system at once, so it can be opened from here.
        let status = LSRegisterURL(target as CFURL, true)
        if status != noErr { NSLog("Oru: %@ could not be registered: %d", target.path, status) }
    }

    /// Puts `staged` in place with an administrator's permission, which the
    /// system asks for in a window of its own; not given, it is a cancel.
    private func placeAsAdministrator(_ staged: URL) throws {
        // From here only that window can call it off.
        onProgress(1)
        let quoted = { (url: URL) in "'" + url.path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let (new, target) = (quoted(staged), quoted(app.target))
        let old = quoted(DiskApp.folder.appendingPathComponent(".\(app.target.lastPathComponent).\(UUID().uuidString.prefix(8)).old"))
        // The old copy steps aside and comes back if the new one cannot take its place.
        let command = """
            if [ -e \(target) ] || [ -L \(target) ]; then /bin/mv \(target) \(old) || exit 1; fi
            if ! /bin/mv \(new) \(target); then [ ! -e \(old) ] || /bin/mv \(old) \(target); exit 1; fi
            /bin/rm -rf \(old) 2>&1 || true
            """
        let prompt = Placement.exists(app.target)
            ? String(localized: "Oru needs an administrator’s permission to replace \(Format.quoted(app.name)).")
            : String(localized: "Oru needs an administrator’s permission to install \(Format.quoted(app.name)).")
        var privileges = " with administrator privileges"
        #if DEBUG
        // The snapshot harness cannot answer the system's window.
        if ProcessInfo.processInfo.environment["PZ_NO_ADMIN"] != nil { privileges = "" }
        #endif
        let r = try DiskImage.run("/usr/bin/osascript", [
            "-e", "on run argv", "-e", "do shell script (item 1 of argv) with prompt (item 2 of argv)" + privileges, "-e", "end run",
            command, prompt,
        ])
        guard r.status == 0 else {
            if r.err.contains("(-128)") { throw CancellationError() }
            // Administrators too are stopped by App 管理, in these words.
            if r.err.contains("Operation not permitted") { throw POSIXError(.EPERM) }
            throw EngineError(.other, "placing \(app.target.path) as an administrator: \(r.err)")
        }
        let left = String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !left.isEmpty { NSLog("Oru: the replaced copy could not be removed: %@", left) }
    }

    /// copyfile(3) keeps everything an app has: links, permissions,
    /// extended attributes, the mark of a downloaded file among them. From
    /// an image that was downloaded, the system marks the copy too.
    private func copy(to staged: URL) throws {
        guard let state = copyfile_state_alloc() else { throw POSIXError(.ENOMEM) }
        defer { copyfile_state_free(state) }
        let step: copyfile_callback_t = { what, stage, state, _, _, context in
            let me = Unmanaged<AppInstall>.fromOpaque(context!).takeUnretainedValue()
            if stage == COPYFILE_ERR || me.isCancelled { return COPYFILE_QUIT }
            var here: off_t = 0
            if what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS {
                copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &here)
                me.report(me.copied + UInt64(here))
            } else if what == COPYFILE_RECURSE_FILE, stage == COPYFILE_FINISH {
                copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &here)
                me.copied += UInt64(here)
                me.report(me.copied)
            }
            return COPYFILE_CONTINUE
        }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(step, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(self).toOpaque())
        guard copyfile(app.url.path, staged.path, state, copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_NOFOLLOW)) == 0 else {
            let code = errno
            if isCancelled { throw CancellationError() }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    /// Marks a downloaded app as put in place by its user, as Finder does.
    /// Without the mark the system runs it from a random read-only folder
    /// (App Translocation). The check at first launch stays.
    private func markAsPlaced(_ staged: URL) throws {
        let (qtn, placedByUser) = ("com.apple.quarantine", 0x0100)
        let size = getxattr(staged.path, qtn, nil, 0, 0, XATTR_NOFOLLOW)
        guard size >= 0 else {
            // Not downloaded.
            if errno == ENOATTR { return }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var value = [UInt8](repeating: 0, count: size)
        guard getxattr(staged.path, qtn, &value, size, 0, XATTR_NOFOLLOW) == size else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        // "flags;time;agent;id", the flags in hexadecimal.
        let text = String(decoding: value, as: UTF8.self)
        let end = text.firstIndex(of: ";") ?? text.endIndex
        guard let flags = Int(text[..<end], radix: 16) else {
            throw EngineError(.other, "quarantine of \(staged.path): \(text)")
        }
        let marked = Array((String(format: "%04x", flags | placedByUser) + text[end...]).utf8)
        guard setxattr(staged.path, qtn, marked, marked.count, 0, XATTR_NOFOLLOW) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Only steps that show: a large app copies in many thousands.
    private func report(_ done: UInt64) {
        guard total > 0 else { return }
        let p = min(Double(done) / Double(total), 1)
        guard p - reported >= 0.005 else { return }
        reported = p
        onProgress(p)
    }
}
