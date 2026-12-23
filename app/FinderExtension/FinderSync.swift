import AppKit
import FinderSync

/// Finder's right-click menu. The extension is sandboxed and does no work
/// itself: each command goes to the app as a oru: request.
final class FinderSync: FIFinderSync {
    override init() {
        super.init()
        // Every folder on every volume: the menu is wanted wherever files are.
        FIFinderSyncController.default().directoryURLs = [URL(fileURLWithPath: "/")]
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        guard menuKind == .contextualMenuForItems,
              let items = FIFinderSyncController.default().selectedItemURLs(), !items.isEmpty else { return nil }
        // What is most likely wanted takes one click; the rest is always in
        // the same place, whatever is selected.
        let menu = NSMenu()
        let more = NSMenu()
        let archives = items.allSatisfy(ArchiveFiles.isArchive)
        if archives { menu.addItem(withTitle: extractTitle, action: #selector(extract(_:)), keyEquivalent: "") }
        (archives ? more : menu).addItem(withTitle: compressTitle(items), action: #selector(compress(_:)), keyEquivalent: "")
        more.addItem(withTitle: String(localized: "Compress and Copy"), action: #selector(compressCopy(_:)), keyEquivalent: "")
        more.addItem(withTitle: String(localized: "Compress with Options…"), action: #selector(compressPanel(_:)), keyEquivalent: "")
        menu.addItem(withTitle: archives ? String(localized: "Compress") : String(localized: "More Ways to Compress"),
                     action: nil, keyEquivalent: "").submenu = more
        return menu
    }

    // The titles say what comes of the command, by the app's own settings
    // and names. That also tells them from Finder's own 压缩.

    private var extractTitle: String {
        guard let folder = Preferences.customDestination else { return String(localized: "Extract Here") }
        return String(localized: "Extract to \(Format.quoted(shortened(FileManager.default.displayName(atPath: folder.path))))")
    }

    private func compressTitle(_ items: [URL]) -> String {
        // As the app gets them, by path: whether one is a folder decides
        // what its name is.
        let files = items.map { URL(fileURLWithPath: $0.path) }
        let ext = PresetStore.savedDefault.options.format.rawValue
        let name = Placement.freeName(Placement.archiveName(for: files), ext: ext, in: files[0].deletingLastPathComponent())
        return String(localized: "Compress as \(Format.quoted(shortened(name) + "." + ext))")
    }

    /// `name` with its middle left out when it would make the menu too wide.
    private func shortened(_ name: String) -> String {
        name.count <= 28 ? name : "\(name.prefix(16))…\(name.suffix(11))"
    }

    @objc func extract(_ sender: NSMenuItem) { send(.extract) }
    @objc func compress(_ sender: NSMenuItem) { send(.compress) }
    @objc func compressCopy(_ sender: NSMenuItem) { send(.compressCopy) }
    @objc func compressPanel(_ sender: NSMenuItem) { send(.compressPanel) }

    private func send(_ verb: Request.Verb) {
        // The selection is read again here, as Finder documents it for actions.
        guard let items = FIFinderSyncController.default().selectedItemURLs(), !items.isEmpty else {
            NSLog("Oru Finder extension: %@ chosen with no selected items", verb.rawValue)
            return
        }
        NSWorkspace.shared.open(Request(verb: verb, files: items).url)
    }
}
