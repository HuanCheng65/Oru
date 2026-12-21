import SwiftUI
import UniformTypeIdentifiers

/// Files dropped on an archive window from elsewhere, to be added to it.
/// Entries dragged out of an archive window are refused before their data
/// is asked for: taking them would extract them only to add copies.
struct AddDrop: DropDelegate {
    let session: ArchiveSession
    /// Hands the files over: the workspace settles name clashes first, the
    /// mini window expands into a workspace first.
    let deliver: ([URL]) -> Void

    func validateDrop(info: DropInfo) -> Bool {
        session.canEdit && !DragFiles.draggingOut && info.hasItemsConforming(to: [.fileURL])
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .copy)
    }

    func performDrop(info: DropInfo) -> Bool {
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
