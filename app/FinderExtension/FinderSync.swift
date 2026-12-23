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
        if items.allSatisfy(ArchiveFiles.isArchive) {
            menu.addItem(withTitle: String(localized: "Extract with Oru"), action: #selector(extract(_:)), keyEquivalent: "")
            more.addItem(withTitle: String(localized: "Compress"), action: #selector(compress(_:)), keyEquivalent: "")
        } else {
            menu.addItem(withTitle: String(localized: "Compress with Oru"), action: #selector(compress(_:)), keyEquivalent: "")
        }
        more.addItem(withTitle: String(localized: "Compress and Copy"), action: #selector(compressCopy(_:)), keyEquivalent: "")
        more.addItem(withTitle: String(localized: "Compress with Options…"), action: #selector(compressPanel(_:)), keyEquivalent: "")
        menu.addItem(withTitle: String(localized: "More Oru Actions"), action: nil, keyEquivalent: "").submenu = more
        return menu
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
