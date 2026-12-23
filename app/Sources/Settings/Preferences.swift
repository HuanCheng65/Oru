import Foundation

/// User settings, stored in UserDefaults. Keys are shared with @AppStorage.
enum Preferences {
    /// The app's own defaults. The Finder extension, a process with another
    /// identifier, reads them by the app's name and cannot write them.
    static let store: UserDefaults = {
        let app = "moe.rion.oru"
        if Bundle.main.bundleIdentifier == app { return .standard }
        guard let shared = UserDefaults(suiteName: app) else { preconditionFailure("no defaults for \(app)") }
        return shared
    }()

    enum DoubleClick: String, CaseIterable { case miniWindow, extract }
    enum AfterExtract: String, CaseIterable { case keep, trash }
    /// Where 记住密码 keeps a password: for its archive alone, or in 密码本.
    enum RememberIn: String, CaseIterable { case archive, book }
    enum Destination: String, CaseIterable { case besideArchive, custom }

    static let doubleClickKey = "doubleClick"
    static let afterExtractKey = "afterExtract"
    static let destinationKey = "destination"
    static let customFolderKey = "customFolder"
    static let rememberInKey = "rememberIn"
    static let viewModesKey = "viewModes"

    static var doubleClick: DoubleClick {
        DoubleClick(rawValue: store.string(forKey: doubleClickKey) ?? "") ?? .miniWindow
    }

    static var afterExtract: AfterExtract {
        AfterExtract(rawValue: store.string(forKey: afterExtractKey) ?? "") ?? .keep
    }

    static var rememberIn: RememberIn {
        RememberIn(rawValue: store.string(forKey: rememberInKey) ?? "") ?? .archive
    }

    /// The one folder chosen for everything extracted; nil when each archive
    /// is extracted next to itself.
    static var customDestination: URL? {
        let mode = Destination(rawValue: store.string(forKey: destinationKey) ?? "") ?? .besideArchive
        guard mode == .custom, let path = store.string(forKey: customFolderKey) else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// Folder that receives extracted files for `archive`.
    static func destination(for archive: URL) -> URL {
        customDestination ?? archive.deletingLastPathComponent()
    }

    /// View mode chosen by hand for a given archive, remembered by path.
    static func viewMode(for archive: URL) -> String? {
        (store.dictionary(forKey: viewModesKey) as? [String: String])?[archive.path]
    }

    static func setViewMode(_ mode: String, for archive: URL) {
        var all = (store.dictionary(forKey: viewModesKey) as? [String: String]) ?? [:]
        all[archive.path] = mode
        store.set(all, forKey: viewModesKey)
    }
}
