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
        let recipe: ArchiveSession.Recipe
        let password: String?
        let quarantine: String
        let name: String
        /// Whose thumbnails give way while the entry is extracted.
        weak var session: ArchiveSession?
    }

    private var jobs: [ObjectIdentifier: Job] = [:]

    /// A drag of entries out of an archive window is under way. Dropped on
    /// another archive window it adds nothing: the drop would extract the
    /// entries only to add copies of them. Dropped on its own window, it
    /// moves them there (see `current`).
    static var draggingOut = false
    /// What the drag under way carries: from which window and which of
    /// its archives (a level's key), which items.
    static var current: (session: ArchiveSession, level: String?, paths: [String])?

    /// The drag under way carries items of the archive `session` shows: a
    /// drop there moves or copies them inside it.
    static func paths(from session: ArchiveSession) -> [String]? {
        guard let c = current, c.session === session, c.level == session.current?.key else { return nil }
        return c.paths
    }

    /// Inside its own window a drag moves, or copies with Option, as Finder does.
    static var copiesInside: Bool { NSEvent.modifierFlags.contains(.option) }

    func item(for node: Node, in session: ArchiveSession) -> NSPasteboardItem? {
        guard let level = session.current else { return nil }
        let item = NSPasteboardItem()
        item.setDataProvider(self, forTypes: [.fileURL])
        // The node's own folder: a search result need not be in the current one.
        jobs[ObjectIdentifier(item)] = Job(handle: level.handle, recipe: session.recipe(for: [node], strip: node.parent, in: level),
                                           password: level.password,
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
                    handle: job.handle, recipe: job.recipe, password: job.password,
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
        context == .withinApplication ? [.move, .copy] : .copy
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        MainActor.assumeIsolated { Self.draggingOut = true }
    }

    nonisolated func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        MainActor.assumeIsolated {
            Self.draggingOut = false
            Self.current = nil
        }
    }
}
