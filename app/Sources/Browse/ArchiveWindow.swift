import AppKit

/// A window showing one archive: the mini window, or the workspace it can
/// be expanded into. The app tracks both kinds together.
@MainActor
protocol ArchiveWindow: NSWindowController {
    var session: ArchiveSession { get }
}

extension MiniWindowController: ArchiveWindow {}
extension WorkspaceWindowController: ArchiveWindow {}
