import AppKit
import Quartz

/// Space-bar preview of entries for an archive window: extracts them to the
/// window's temporary folder and shows them in the shared Quick Look panel.
/// The window controller takes panel control and hands it here.
@MainActor
final class QuickLookSource: NSObject, QLPreviewPanelDataSource {
    private var items: [URL] = []

    func toggle(_ nodes: [Node], in session: ArchiveSession) {
        let panel = QLPreviewPanel.shared()!
        if panel.isVisible {
            panel.orderOut(nil)
            return
        }
        let files = nodes.filter { !$0.isDir }
        guard !files.isEmpty else { return }
        session.materialize(files) { [weak self, weak session] r in
            guard let self, let session else { return }
            switch r {
            case .success(let urls):
                self.items = urls
                QLPreviewPanel.shared().makeKeyAndOrderFront(nil)
                QLPreviewPanel.shared().reloadData()
            case .failure(let e):
                session.show(ArchiveSession.problem(for: e, name: files[0].name, archive: session.archiveURL))
            }
        }
    }

    func begin(_ panel: QLPreviewPanel) { panel.dataSource = self }
    func end(_ panel: QLPreviewPanel) { panel.dataSource = nil }

    static func closePanel() {
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
            QLPreviewPanel.shared().orderOut(nil)
        }
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { items.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { items[index] as NSURL }
    }
}
