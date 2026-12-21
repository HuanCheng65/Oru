import SwiftUI
import UniformTypeIdentifiers

/// Files dropped on an archive window from elsewhere, to be added to it,
/// or its own items dropped on it, moved (copied with Option) to `folder`.
/// Entries dragged out of another archive window are refused before their
/// data is asked for: taking them would extract them only to add copies.
struct AddDrop: DropDelegate {
    let session: ArchiveSession
    /// Where its own items go; nil where they cannot (the mini window, which
    /// does not edit).
    var folder: String?
    /// Hands files over: the workspace settles name clashes first, the
    /// mini window expands into a workspace first.
    let deliver: ([URL]) -> Void
    /// Set while a drop it would take hovers over it, to highlight it.
    var targeted: Binding<Bool>? = nil
    /// The level `folder` is in, for a path bar item: a folder of an
    /// archive around the one shown takes no drop, edits going to the one shown.
    var level: Int? = nil

    func dropEntered(info: DropInfo) {
        if validateDrop(info: info) { targeted?.wrappedValue = true }
    }

    func dropExited(info: DropInfo) {
        targeted?.wrappedValue = false
    }

    private var inside: [String]? {
        guard let folder, let paths = DragFiles.paths(from: session) else { return nil }
        let moving = session.movable(paths, into: folder, copy: DragFiles.copiesInside)
        return moving.isEmpty ? nil : paths
    }

    func validateDrop(info: DropInfo) -> Bool {
        guard session.canEdit else {
            // Files from elsewhere, refused for the archive's format alone.
            if !DragFiles.draggingOut { session.explainReadOnly() }
            return false
        }
        if let level, level != session.levels.count - 1 { return false }
        if DragFiles.draggingOut { return inside != nil }
        return info.hasItemsConforming(to: [.fileURL])
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard DragFiles.draggingOut else { return DropProposal(operation: .copy) }
        guard inside != nil else { return DropProposal(operation: .forbidden) }
        return DropProposal(operation: DragFiles.copiesInside ? .copy : .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        targeted?.wrappedValue = false
        if DragFiles.draggingOut {
            guard let folder, let paths = inside else { return false }
            session.onMoveRequest?(paths, folder, DragFiles.copiesInside)
            return true
        }
        let providers = info.itemProviders(for: [.fileURL])
        let found = Found(count: providers.count)
        let group = DispatchGroup()
        for (i, p) in providers.enumerated() {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { url, error in
                DispatchQueue.main.async {
                    found.set(i, url, error)
                    group.leave()
                }
            }
        }
        let (session, deliver) = (session, deliver)
        group.notify(queue: .main) {
            MainActor.assumeIsolated {
                if let error = found.error {
                    session.show(ArchiveSession.Problem(title: String(localized: "Can’t add to \(Format.quoted(session.displayName))"),
                                                        message: nil, detail: String(describing: error)))
                    return
                }
                deliver(found.urls.compactMap { $0 })
            }
        }
        return true
    }

    /// The dropped files as they arrive, in the order dropped; filled on the main queue.
    private final class Found: @unchecked Sendable {
        var urls: [URL?]
        var error: Error?

        init(count: Int) { urls = Array(repeating: nil, count: count) }

        func set(_ i: Int, _ url: URL?, _ error: Error?) {
            urls[i] = url
            if let error, self.error == nil { self.error = error }
        }
    }
}

extension View {
    /// Takes drops for `folder` of the workspace: files from elsewhere are
    /// added there, the archive's own items moved (copied with Option) there.
    func dropsIn(_ session: ArchiveSession, folder: String, level: Int? = nil, targeted: Binding<Bool>? = nil) -> some View {
        onDrop(of: [.fileURL], delegate: AddDrop(session: session, folder: folder, deliver: { [session] urls in
            session.onAddRequest?(urls, folder)
        }, targeted: targeted, level: level))
    }
}
