import AppKit
import SwiftUI

/// Dragging entries out of the mini window and the icon views, as the
/// workspace list does (DragFiles), so several entries go at once.
@MainActor
enum DragOut {
    private static let files = DragFiles()

    /// What a drag from `node` carries: the selection when the node is in
    /// it, as in Finder, else the node alone.
    static func nodes(from node: Node, in session: ArchiveSession) -> [Node] {
        session.selection.contains(node.path) ? session.selectedNodes : [node]
    }

    static func item(for node: Node, in session: ArchiveSession) -> NSPasteboardItem? {
        files.item(for: node, in: session)
    }

    /// Starts the drag from the mouse event under way. SwiftUI's own drag
    /// carries one item and has the system copy it, losing the file's date.
    fileprivate static func begin(from node: Node, in session: ArchiveSession) {
        guard let event = NSApp.currentEvent, event.type == .leftMouseDragged,
              let view = event.window?.contentView else {
            NSLog("Oru: drag from %@ without a mouse drag under way", node.path)
            return
        }
        let at = view.convert(event.locationInWindow, from: nil)
        let items: [NSDraggingItem] = nodes(from: node, in: session).enumerated().compactMap { i, n in
            guard let writer = files.item(for: n, in: session) else { return nil }
            let item = NSDraggingItem(pasteboardWriter: writer)
            let icon = Icons.forEntry(name: n.name, isDir: n.isDir)
            // Stacked a little, as Finder shows several files in a drag.
            let offset = CGFloat(min(i, 4)) * 4
            item.setDraggingFrame(NSRect(x: at.x - 20 + offset, y: at.y - 20 - offset, width: 40, height: 40), contents: icon)
            return item
        }
        guard !items.isEmpty else { return }
        DragFiles.current = (session, session.current?.key, nodes(from: node, in: session).map(\.path))
        view.beginDraggingSession(with: items, event: event, source: files)
    }
}

extension View {
    /// Drags `node` (with the rest of the selection) out of the archive.
    func dragsOut(_ node: Node, in session: ArchiveSession) -> some View {
        modifier(DragOutGesture(node: node, session: session))
    }
}

private struct DragOutGesture: ViewModifier {
    let node: Node
    @ObservedObject var session: ArchiveSession
    @State private var started = false

    func body(content: Content) -> some View {
        content.gesture(DragGesture(minimumDistance: 4)
            .onChanged { _ in
                guard !started else { return }
                started = true
                DragOut.begin(from: node, in: session)
            }
            .onEnded { _ in started = false })
    }
}
