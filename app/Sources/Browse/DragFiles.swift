import AppKit

/// Dragging entries out of an archive, from every view that lists them.
///
/// Each entry goes on the drag pasteboard as a file URL that is filled in
/// only when the drop target asks for it: the entry is extracted then, into
/// a temporary folder that outlives the window, and its URL handed over.
/// File promises were tried first and kept the archive's dates, but chat
/// apps (QQ) take no promises; a file URL they read, and Finder copies it
/// keeping its modification time and extended attributes.
///
/// Some targets ask for the data while the drag merely hovers over them,
/// which starts the extraction early; a large entry then makes the drag
/// wait for it.
@MainActor
final class DragFiles: NSObject, NSPasteboardItemDataProvider, NSDraggingSource {
    /// What writing one entry needs, taken when the drag starts.
    private struct Job {
        let handle: ArchiveHandle
        let indices: [UInt32]
        let strip: String
        let password: String?
        let quarantine: String
        let name: String
        /// Whose thumbnails give way while the entry is extracted.
        weak var session: ArchiveSession?
    }

    private var jobs: [ObjectIdentifier: Job] = [:]

    func item(for node: Node, in session: ArchiveSession) -> NSPasteboardItem? {
        guard let level = session.current else { return nil }
        let item = NSPasteboardItem()
        item.setDataProvider(self, forTypes: [.fileURL])
        jobs[ObjectIdentifier(item)] = Job(handle: level.handle, indices: level.tree.indices(for: [node]),
                                           // The node's own folder: a search result need not be in the current one.
                                           strip: node.parent, password: level.password,
                                           quarantine: session.archiveURL.path, name: node.name,
                                           session: session)
        return item
    }

    nonisolated func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        MainActor.assumeIsolated {
            guard type == .fileURL, let job = jobs[ObjectIdentifier(item)] else {
                preconditionFailure("asked for \(type.rawValue) of an item this drag did not make")
            }
            job.session?.thumbnails.hold()
            defer { job.session?.thumbnails.release() }
            do {
                let url = try ArchiveSession.materializeBlocking(
                    handle: job.handle, indices: job.indices, strip: job.strip, password: job.password,
                    quarantineFrom: job.quarantine, name: job.name, in: TempFiles.newFolder())
                item.setString(url.absoluteString, forType: .fileURL)
            } catch {
                // The pasteboard has no way to report it: the target gets nothing.
                NSLog("Oru: could not extract %@ for a drag: %@", job.name, String(describing: error))
            }
        }
    }

    nonisolated func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {}

    nonisolated func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}
