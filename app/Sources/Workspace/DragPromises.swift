import AppKit
import UniformTypeIdentifiers

/// Drag-out from the workspace list as file promises. The file is written
/// only where it is dropped, copied with its attributes from an extracted
/// temporary copy, so it keeps the modification time the archive records:
/// with a plain file representation the system made the copy and stamped
/// it with the time of the drop.
final class DragPromises: NSObject, NSFilePromiseProviderDelegate {
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.qualityOfService = .userInitiated
        return q
    }()

    /// What writing one promise needs, taken when the drag starts.
    private struct Job {
        let handle: ArchiveHandle
        let indices: [UInt32]
        let strip: String
        let password: String?
        let quarantine: String
        let name: String
        let temps: TempScope
    }

    @MainActor
    func promise(for node: Node, in session: ArchiveSession) -> NSFilePromiseProvider? {
        guard let level = session.current else { return nil }
        let type: UTType = node.isDir ? .folder : (UTType(filenameExtension: node.ext) ?? .data)
        let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
        provider.userInfo = Job(handle: level.handle, indices: level.tree.indices(for: [node]),
                                // The node's own folder: a search result need not be in the current one.
                                strip: node.parent, password: level.password,
                                quarantine: session.archiveURL.path, name: node.name, temps: session.windowTemps)
        return provider
    }

    private func job(_ provider: NSFilePromiseProvider) -> Job {
        guard let job = provider.userInfo as? Job else {
            preconditionFailure("a file promise without its job: \(String(describing: provider.userInfo))")
        }
        return job
    }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        job(provider).name
    }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { queue }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        let j = job(provider)
        do {
            let copy = try ArchiveSession.materializeBlocking(
                handle: j.handle, indices: j.indices, strip: j.strip, password: j.password,
                quarantineFrom: j.quarantine, name: j.name, in: j.temps)
            // copyItem keeps the modification time and extended attributes
            // (the quarantine flag among them).
            try FileManager.default.copyItem(at: copy, to: url)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }
}
