import AppKit
import SwiftUI

/// The field an item's name becomes while it is renamed in the icon,
/// column and gallery views, behaving as the list's does: the name
/// without its extension chosen, Return or a click elsewhere renames,
/// Esc keeps the name, and a name that cannot be used is explained, then
/// asked for again.
struct RenameField: NSViewRepresentable {
    let session: ArchiveSession
    let node: Node
    var size: CGFloat = 13
    var alignment: NSTextAlignment = .natural
    /// Gives the keyboard back to the view the item is in.
    let onEnd: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(session: session, node: node, onEnd: onEnd) }

    func makeNSView(context: Context) -> NSTextField {
        let field = Field(string: node.name)
        field.stem = node.isDir ? node.name : (node.name as NSString).deletingPathExtension
        field.font = .systemFont(ofSize: size)
        field.alignment = alignment
        field.isBordered = true
        field.drawsBackground = true
        field.focusRingType = .exterior
        field.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {}

    /// Takes the keyboard once in a window, its stem chosen: a lazy grid
    /// puts a new item's view there only after it is made.
    final class Field: NSTextField {
        var stem = ""
        private var focused = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, !focused else { return }
            focused = true
            // After the update that placed it, which may still move the keyboard.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window, window.makeFirstResponder(self) else { return }
                self.currentEditor()?.selectedRange = NSRange(location: 0, length: (self.stem as NSString).length)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        let session: ArchiveSession
        let node: Node
        let onEnd: () -> Void
        /// Ending removes the field, which ends its editing once more.
        private var ended = false

        init(session: ArchiveSession, node: Node, onEnd: @escaping () -> Void) {
            self.session = session
            self.node = node
            self.onEnd = onEnd
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            guard !ended, let field = obj.object as? NSTextField else { return }
            ended = true
            let name = field.stringValue
            let window = field.window
            session.renaming = nil
            onEnd()
            if (obj.userInfo?["NSTextMovement"] as? Int) == NSTextMovement.cancel.rawValue || name == node.name { return }
            if let problem = session.check(name, for: node) {
                guard problem != .empty, let window else { return }
                WorkspaceWindowController.explain(problem, name: name, in: window) { [session, node] in
                    session.renaming = node.path
                }
                return
            }
            session.rename(node, to: name)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            // Esc ends editing as a cancel rather than reaching the window.
            guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
            ended = true
            session.renaming = nil
            onEnd()
            return true
        }
    }
}

extension FocusState<Bool>.Binding {
    /// The keyboard back to a view after renaming in place: the field had
    /// it, and SwiftUI sees no change in a focus it still thinks it has.
    func refocus() {
        wrappedValue = false
        DispatchQueue.main.async { wrappedValue = true }
    }
}
