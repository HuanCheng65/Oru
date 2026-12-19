import Foundation

/// User settings, stored in UserDefaults. Keys are shared with @AppStorage.
enum Preferences {
    enum DoubleClick: String, CaseIterable { case miniWindow, extract }
    enum AfterExtract: String, CaseIterable { case keep, trash }
    enum Destination: String, CaseIterable { case besideArchive, custom }

    static let doubleClickKey = "doubleClick"
    static let afterExtractKey = "afterExtract"
    static let destinationKey = "destination"
    static let customFolderKey = "customFolder"
    static let viewModesKey = "viewModes"

    static var doubleClick: DoubleClick {
        DoubleClick(rawValue: UserDefaults.standard.string(forKey: doubleClickKey) ?? "") ?? .miniWindow
    }

    static var afterExtract: AfterExtract {
        AfterExtract(rawValue: UserDefaults.standard.string(forKey: afterExtractKey) ?? "") ?? .keep
    }

    /// Folder that receives extracted files for `archive`.
    static func destination(for archive: URL) -> URL {
        let mode = Destination(rawValue: UserDefaults.standard.string(forKey: destinationKey) ?? "") ?? .besideArchive
        if mode == .custom, let path = UserDefaults.standard.string(forKey: customFolderKey) {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return archive.deletingLastPathComponent()
    }

    /// View mode chosen by hand for a given archive, remembered by path.
    static func viewMode(for archive: URL) -> String? {
        (UserDefaults.standard.dictionary(forKey: viewModesKey) as? [String: String])?[archive.path]
    }

    static func setViewMode(_ mode: String, for archive: URL) {
        var all = (UserDefaults.standard.dictionary(forKey: viewModesKey) as? [String: String]) ?? [:]
        all[archive.path] = mode
        UserDefaults.standard.set(all, forKey: viewModesKey)
    }
}
