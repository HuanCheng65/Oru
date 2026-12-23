import SwiftUI

/// How an archive is made: everything a preset holds. Not in it, as they
/// belong to one archive: its name, its place and the password itself.
struct CompressOptions: Codable, Equatable {
    enum VolumeUnit: String, Codable { case mb, gb }
    /// What to do about files that may hold keys or passwords.
    enum SensitiveFiles: String, Codable { case remind, exclude, include }

    var format: CompressRequest.Format
    var level: CompressRequest.Level
    var usePassword = false
    /// ZIP only.
    var encryption: CompressRequest.Encryption = .standard
    /// 7z only: the file names are encrypted too, so nothing is listed
    /// without the password.
    var encryptNames = false
    var split = false
    var volumeSize = 100
    var volumeUnit: VolumeUnit = .mb
    var keepMacMetadata: Bool
    var windowsNames: Bool
    var excludeGitIgnored = false
    var excludeVersionControl = false
    var sensitiveFiles: SensitiveFiles = .remind
    /// Patterns as in a .gitignore.
    var excludedNames: [String] = []

    /// The options as they apply to the format: those with no meaning there
    /// are put to one value, so that they make no difference.
    var effective: CompressOptions {
        var o = self
        o.level = effectiveLevel
        if format.isTar { o.usePassword = false }
        if !o.usePassword || format != .zip { o.encryption = .standard }
        if !o.usePassword || format != .sevenZ { o.encryptNames = false }
        if !split {
            o.volumeSize = 100
            o.volumeUnit = .mb
        }
        return o
    }

    /// A plain tar is only packed; xz and zstd always compress.
    var effectiveLevel: CompressRequest.Level {
        switch format {
        case .tar: .store
        case .tarXz, .tarZst: level == .store ? .fast : level
        case .zip, .sevenZ, .tarGz: level
        }
    }

    var volumeBytes: UInt64? {
        split ? UInt64(volumeSize) * (volumeUnit == .gb ? 1_000_000_000 : 1_000_000) : nil
    }

    var exclusions: Int { (excludeGitIgnored ? 1 : 0) + (excludeVersionControl ? 1 : 0) + excludedNames.count }
}

extension CompressRequest.Format {
    static let all: [CompressRequest.Format] = [.zip, .sevenZ, .tar, .tarGz, .tarXz, .tarZst]

    var isTar: Bool {
        switch self {
        case .zip, .sevenZ: false
        case .tar, .tarGz, .tarXz, .tarZst: true
        }
    }
}

/// A named set of options. The ones that come with Oru cannot be changed.
struct CompressPreset: Codable, Identifiable, Equatable {
    let id: String
    var name: String
    /// An SF Symbol.
    var symbol: String
    var options: CompressOptions

    var isBuiltIn: Bool { Self.builtIn.contains { $0.id == id } }

    /// What it is for, in a line.
    var summary: String {
        switch id {
        case "universal": return String(localized: "Works on Windows")
        case "backup": return String(localized: "Keeps Mac info")
        case "server": return String(localized: "Keeps permissions")
        default: break
        }
        let o = options.effective
        var parts = [o.format.rawValue.uppercased()]
        if o.usePassword { parts.append(String(localized: "password", comment: "In a preset's summary, after the format")) }
        if o.exclusions > 0 { parts.append(String(localized: "excludes \(o.exclusions)", comment: "In a preset's summary, after the format: how many kinds of files it leaves out")) }
        if o.split { parts.append(String(localized: "in parts", comment: "In a preset's summary, after the format: a split archive")) }
        return parts.joined(separator: String(localized: "preset.separator", defaultValue: ", ", comment: "Between the parts of a preset's summary"))
    }

    static let builtIn = [
        CompressPreset(id: "universal", name: String(localized: "Universal", comment: "A compression preset"), symbol: "paperplane",
                       options: CompressOptions(format: .zip, level: .normal, keepMacMetadata: false, windowsNames: true)),
        CompressPreset(id: "backup", name: String(localized: "Backup"), symbol: "archivebox",
                       options: CompressOptions(format: .sevenZ, level: .small, keepMacMetadata: true, windowsNames: false,
                                                sensitiveFiles: .include)),
        CompressPreset(id: "server", name: String(localized: "Server", comment: "A compression preset"), symbol: "server.rack",
                       options: CompressOptions(format: .tarGz, level: .normal, keepMacMetadata: false, windowsNames: false)),
    ]

    static let symbols = [
        "paperplane", "archivebox", "server.rack", "star", "heart", "flag", "person",
        "person.2", "briefcase", "building.2", "graduationcap", "house", "envelope", "tray.and.arrow.up",
        "icloud", "externaldrive", "globe", "network", "folder", "doc.text", "photo",
        "film", "music.note", "paintbrush", "chevron.left.forwardslash.chevron.right", "terminal", "hammer", "gearshape",
        "shippingbox", "cube", "lock", "key", "shield", "clock", "calendar",
        "tag", "book", "camera", "gamecontroller", "cart", "leaf", "bolt",
    ]
}

/// The presets in the user's order, and which one is used at first.
@MainActor
final class PresetStore: ObservableObject {
    static let shared = PresetStore()

    @Published private(set) var presets: [CompressPreset]
    /// The one a new window starts with, and 用 Oru 压缩 uses.
    @Published var defaultID: String { didSet { save() } }

    private struct Stored: Codable {
        /// Every preset's id, in order.
        var order: [String]
        var custom: [CompressPreset]
        var defaultID: String
    }

    nonisolated private static let key = "compressPresets"

    private init() { (presets, defaultID) = Self.saved() }

    nonisolated private static func saved() -> (presets: [CompressPreset], defaultID: String) {
        guard let data = Preferences.store.data(forKey: key) else {
            return (CompressPreset.builtIn, CompressPreset.builtIn[0].id)
        }
        let stored: Stored
        do {
            stored = try JSONDecoder().decode(Stored.self, from: data)
        } catch {
            // Only `save` writes it. Going on would replace the user's
            // presets with nothing at the next save.
            fatalError("the presets saved in the preferences cannot be read: \(error)")
        }
        let known = CompressPreset.builtIn + stored.custom
        // A later version may bring another of its own, not in the order yet.
        let presets = stored.order.compactMap { id in known.first { $0.id == id } } + known.filter { !stored.order.contains($0.id) }
        return (presets, stored.defaultID)
    }

    var defaultPreset: CompressPreset { Self.find(defaultID, in: presets) }

    /// The default preset as it is saved now, for the Finder extension: it
    /// goes on running while the app changes the presets.
    nonisolated static var savedDefault: CompressPreset {
        let (presets, id) = saved()
        return find(id, in: presets)
    }

    nonisolated private static func find(_ id: String, in presets: [CompressPreset]) -> CompressPreset {
        guard let p = presets.first(where: { $0.id == id }) else { preconditionFailure("the default preset \(id) does not exist") }
        return p
    }

    func preset(_ id: String) -> CompressPreset? { presets.first { $0.id == id } }

    func add(name: String, symbol: String, options: CompressOptions) -> CompressPreset {
        let p = CompressPreset(id: UUID().uuidString, name: name, symbol: symbol, options: options)
        presets.append(p)
        save()
        return p
    }

    /// Changes one of the user's own.
    func change(_ id: String, _ body: (inout CompressPreset) -> Void) {
        guard let i = presets.firstIndex(where: { $0.id == id }), !presets[i].isBuiltIn else {
            preconditionFailure("\(id) is not a preset of the user's")
        }
        body(&presets[i])
        save()
    }

    func remove(_ id: String) {
        guard let p = preset(id), !p.isBuiltIn else { preconditionFailure("\(id) is not a preset of the user's") }
        presets.removeAll { $0.id == id }
        if defaultID == id { defaultID = CompressPreset.builtIn[0].id }
        save()
    }

    func move(from: IndexSet, to: Int) {
        presets.move(fromOffsets: from, toOffset: to)
        save()
    }

    private func save() {
        let stored = Stored(order: presets.map(\.id), custom: presets.filter { !$0.isBuiltIn }, defaultID: defaultID)
        do {
            Preferences.store.set(try JSONEncoder().encode(stored), forKey: Self.key)
        } catch {
            preconditionFailure("presets cannot be encoded: \(error)")
        }
    }
}
