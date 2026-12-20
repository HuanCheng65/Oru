import AppKit
import UniformTypeIdentifiers

/// Dragging an entry out: the file is written only when a destination asks
/// for it, into a temporary folder the drop target copies from.
enum DragOut {
    @MainActor
    static func provider(for node: Node, session: ArchiveSession) -> NSItemProvider {
        let provider = NSItemProvider()
        guard let level = session.current else { return provider }
        let handle = level.handle
        let indices = level.tree.indices(for: [node])
        // The node's own folder: a search result need not be in the current one.
        let strip = node.parent
        let password = level.password
        let quarantine = session.archiveURL.path
        let temps = session.windowTemps
        let name = node.name
        provider.suggestedName = name
        var types: [UTType] = node.isDir ? [.folder] : [.data]
        if !node.isDir, let specific = UTType(filenameExtension: node.ext), specific != .data {
            types.append(specific)
        }
        for type in types {
            provider.registerFileRepresentation(for: type, visibility: .all, openInPlace: false) { completion in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let url = try ArchiveSession.materializeBlocking(
                            handle: handle, indices: indices, strip: strip,
                            password: password, quarantineFrom: quarantine, name: name, in: temps)
                        completion(url, false, nil)
                    } catch {
                        completion(nil, false, error)
                    }
                }
                return nil
            }
        }
        return provider
    }
}
