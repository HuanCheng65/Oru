import AppKit
import UniformTypeIdentifiers

/// One row of Settings › Formats: an archive format and the file types the
/// system gives its extensions today (another app may declare them).
struct ArchiveFormat: Identifiable {
    let id: String
    let name: String
    let extensions: [String]

    /// Undeclared (dynamic) types are left out: a default app set for one
    /// would not follow the extension once some app declares it.
    var types: [UTType] {
        var seen = Set<String>()
        return extensions.compactMap { UTType(filenameExtension: $0) }
            .filter { $0.isDeclared && seen.insert($0.identifier).inserted }
    }
}

/// Which formats open in Oru when double-clicked. Programs, comics and other
/// files that are archives inside (.jar, .apk, .cbz) are not among them:
/// they have apps of their own, and Oru opens them when asked to.
/// Only the user changes this: the app declares itself an alternate handler,
/// never the default.
/// Taking a format records the app that opened it; giving it back restores
/// that app, as macOS has no way to unset a default.
enum ArchiveFormats {
    static let all: [ArchiveFormat] = [
        ArchiveFormat(id: "zip", name: "ZIP", extensions: ["zip"]),
        ArchiveFormat(id: "7z", name: "7Z", extensions: ["7z"]),
        ArchiveFormat(id: "rar", name: "RAR", extensions: ["rar"]),
        ArchiveFormat(id: "tar", name: "TAR", extensions: ["tar"]),
        ArchiveFormat(id: "gzip", name: "GZIP", extensions: ["gz", "tgz"]),
        ArchiveFormat(id: "bzip2", name: "BZIP2", extensions: ["bz2", "tbz2"]),
        ArchiveFormat(id: "xz", name: "XZ", extensions: ["xz", "txz"]),
        ArchiveFormat(id: "zstd", name: "Zstandard", extensions: ["zst", "tzst"]),
        ArchiveFormat(id: "lzma", name: "LZMA", extensions: ["lzma", "tlz"]),
        ArchiveFormat(id: "lzip", name: "LZIP", extensions: ["lz"]),
        ArchiveFormat(id: "lz4", name: "LZ4", extensions: ["lz4", "tlz4"]),
        ArchiveFormat(id: "brotli", name: "Brotli", extensions: ["br", "tbr"]),
        ArchiveFormat(id: "z", name: "Z", extensions: ["z", "taz"]),
        ArchiveFormat(id: "cab", name: "CAB", extensions: ["cab"]),
        ArchiveFormat(id: "lzh", name: "LZH", extensions: ["lzh", "lha"]),
        ArchiveFormat(id: "arj", name: "ARJ", extensions: ["arj"]),
        ArchiveFormat(id: "cpio", name: "CPIO", extensions: ["cpio"]),
        ArchiveFormat(id: "xar", name: "XAR", extensions: ["xar"]),
        ArchiveFormat(id: "deb", name: "DEB", extensions: ["deb"]),
        ArchiveFormat(id: "rpm", name: "RPM", extensions: ["rpm"]),
        ArchiveFormat(id: "iso", name: "ISO", extensions: ["iso"]),
        ArchiveFormat(id: "dmg", name: String(localized: "DMG Disk Image"), extensions: ["dmg"]),
        ArchiveFormat(id: "split", name: String(localized: "Split archive", comment: "A format in Settings › Formats: the first part (.001) of an archive split into parts"),
                      extensions: ["001"]),
    ]

    /// Who opens a format now.
    struct Handling: Equatable {
        /// Every type of the format opens in Oru.
        var isOru: Bool
        /// Some type of the format opens in Oru (all of them, or only some
        /// when the user kept another app for the rest).
        var holdsAny: Bool
        /// The apps that open its types, by name; Oru first when it holds
        /// only some of them.
        var apps: [String]
        /// No other app could take back a type Oru holds.
        var cannotRelease: Bool
    }

    private static let previousKey = "previousHandlers"
    private static let archiveUtility = "com.apple.archiveutility"

    static func handling(_ format: ArchiveFormat) -> Handling {
        let held = format.types.filter(isOru)
        var apps: [String] = held.isEmpty ? [] : ["Oru"]
        for type in format.types where !isOru(type) {
            guard let app = NSWorkspace.shared.urlForApplication(toOpen: type) else { continue }
            let name = displayName(app)
            if !apps.contains(name) { apps.append(name) }
        }
        return Handling(isOru: !format.types.isEmpty && held.count == format.types.count,
                        holdsAny: !held.isEmpty,
                        apps: apps,
                        cannotRelease: held.contains { releaseTarget(for: $0) == nil })
    }

    private static func isOru(_ type: UTType) -> Bool {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: type) else { return false }
        return Bundle(url: app)?.bundleIdentifier == Bundle.main.bundleIdentifier
    }

    /// Opens every type of the format in Oru, recording the app each came
    /// from. Types Oru holds already are left alone: each change is a
    /// confirmation the user has to answer.
    static func claim(_ format: ArchiveFormat) async throws {
        let me = Bundle.main.bundleURL
        var previous = UserDefaults.standard.dictionary(forKey: previousKey) as? [String: String] ?? [:]
        for type in format.types where !isOru(type) {
            if let app = NSWorkspace.shared.urlForApplication(toOpen: type) {
                previous[type.identifier] = app.path
                UserDefaults.standard.set(previous, forKey: previousKey)
            }
            try await NSWorkspace.shared.setDefaultApplication(at: me, toOpen: type)
        }
    }

    /// Gives every type of the format that Oru holds back: to the app
    /// recorded when Oru took it, or else to another app that opens it. The
    /// caller offers this only when `handling(_:).cannotRelease` is false.
    static func release(_ format: ArchiveFormat) async throws {
        var previous = UserDefaults.standard.dictionary(forKey: previousKey) as? [String: String] ?? [:]
        for type in format.types where isOru(type) {
            guard let target = releaseTarget(for: type) else {
                preconditionFailure("\(type.identifier) has no app to give it back to")
            }
            try await NSWorkspace.shared.setDefaultApplication(at: target, toOpen: type)
            previous[type.identifier] = nil
            UserDefaults.standard.set(previous, forKey: previousKey)
        }
    }

    /// The app a type goes back to: the one recorded when Oru took it, if
    /// it still opens the type; otherwise Archive Utility, then any other.
    private static func releaseTarget(for type: UTType) -> URL? {
        let candidates = NSWorkspace.shared.urlsForApplications(toOpen: type)
            .filter { Bundle(url: $0)?.bundleIdentifier != Bundle.main.bundleIdentifier }
        let previous = UserDefaults.standard.dictionary(forKey: previousKey) as? [String: String] ?? [:]
        if let path = previous[type.identifier], let recorded = candidates.first(where: { $0.path == path }) {
            return recorded
        }
        return candidates.first { Bundle(url: $0)?.bundleIdentifier == archiveUtility } ?? candidates.first
    }

    /// The user chose Keep in the system's confirmation (macOS asks for
    /// every type a default changes for): NSCocoaErrorDomain 256 over
    /// userCanceledErr (-128). The rest of a batch is not asked then.
    static func isDeclined(_ error: Error) -> Bool {
        var e: NSError? = error as NSError
        while let current = e {
            if current.code == userCanceledErr || (current.domain == NSCocoaErrorDomain && current.code == NSUserCancelledError) {
                return true
            }
            e = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    private static func displayName(_ app: URL) -> String {
        let name = FileManager.default.displayName(atPath: app.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }
}
