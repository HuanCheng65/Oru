import AppKit
import SwiftUI

/// 位置 as the system's own pop-up button: its menu opens with the chosen
/// folder over the button, marked, as in save panels.
struct LocationMenu: NSViewRepresentable {
    @ObservedObject var model: CompressModel
    @Environment(\.isEnabled) private var isEnabled

    func makeCoordinator() -> Coordinator { Coordinator(model) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let b = NSPopUpButton(frame: .zero, pullsDown: false)
        b.target = context.coordinator
        b.action = #selector(Coordinator.chosen(_:))
        b.autoenablesItems = false
        b.controlSize = .large
        b.setContentHuggingPriority(.defaultLow, for: .horizontal)
        b.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        b.setAccessibilityLabel(String(localized: "Location"))
        return b
    }

    func updateNSView(_ b: NSPopUpButton, context: Context) {
        b.isEnabled = isEnabled
        let menu = NSMenu()
        menu.autoenablesItems = false
        add(model.originalFolder, to: menu)
        if model.archive == nil {
            let item = NSMenuItem(title: String(localized: "Clipboard"), action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: "clipboard", accessibilityDescription: nil)
            item.representedObject = Pasteboard()
            menu.addItem(item)
        }
        menu.addItem(.separator())
        model.usualFolders.forEach { add($0, to: menu) }
        let recent = model.recentFolders
        if !recent.isEmpty {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: String(localized: "Recent Locations")))
            recent.forEach { add($0, to: menu) }
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: String(localized: "Other…"), action: nil, keyEquivalent: ""))
        b.menu = menu
        // Set to a folder in none of the lists (only the harness does).
        if !menu.items.contains(where: isChosen) { add(model.folder, to: menu, at: 0) }
        b.select(menu.items.first(where: isChosen))
    }

    /// Marks the item that is no folder.
    fileprivate struct Pasteboard {}

    private func isChosen(_ item: NSMenuItem) -> Bool {
        if item.representedObject is Pasteboard { return model.copies }
        return (item.representedObject as? URL).map { CompressModel.same($0, model.folder) } ?? false
    }

    /// A folder as Finder names it (下载, not Downloads).
    private func add(_ url: URL, to menu: NSMenu, at index: Int? = nil) {
        let item = NSMenuItem(title: FileManager.default.displayName(atPath: url.path), action: nil, keyEquivalent: "")
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 16, height: 16)
        item.image = icon
        item.representedObject = url
        menu.insertItem(item, at: index ?? menu.numberOfItems)
    }

    @MainActor final class Coordinator: NSObject {
        let model: CompressModel
        init(_ model: CompressModel) { self.model = model }

        @objc func chosen(_ sender: NSPopUpButton) {
            switch sender.selectedItem?.representedObject {
            case is Pasteboard: model.copyToPasteboard()
            case let url as URL: model.folder = url
            default: model.chooseFolder()
            }
        }
    }
}
