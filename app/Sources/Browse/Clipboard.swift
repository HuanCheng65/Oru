import AppKit

/// 拷贝 (⌘C) and 粘贴 (⌘V) of archive items, as Finder does with files.
///
/// Copied items go on the pasteboard as drag-out does (DragFiles): file
/// URLs filled in only when the pasting app asks, so pasting in Finder
/// extracts them then. Pasted back into their own archive they are
/// copied inside it, nothing extracted.
@MainActor
enum Clipboard {
    private final class Owner {
        weak var session: ArchiveSession?
        /// The key of the archive the items are in: pasted in another one
        /// of the window, they are extracted and added, as from elsewhere.
        let level: String?
        let paths: [String]
        let changeCount: Int

        init(session: ArchiveSession, level: String?, paths: [String], changeCount: Int) {
            self.session = session
            self.level = level
            self.paths = paths
            self.changeCount = changeCount
        }
    }

    /// The general pasteboard; the snapshot harness uses one of its own,
    /// never the user's.
    private static let board: NSPasteboard = {
        #if DEBUG
        if let name = ProcessInfo.processInfo.environment["PZ_PASTEBOARD"] { return NSPasteboard(name: .init(name)) }
        #endif
        return .general
    }()

    /// What this app last put on the pasteboard, while it is still there.
    private static var owner: Owner?

    static func copy(_ nodes: [Node], from session: ArchiveSession) {
        let items = nodes.compactMap { DragOut.item(for: $0, in: session) }
        guard !items.isEmpty else { return }
        let pb = board
        pb.clearContents()
        guard pb.writeObjects(items) else {
            preconditionFailure("the pasteboard refused the copied items")
        }
        owner = Owner(session: session, level: session.current?.key, paths: nodes.map(\.path), changeCount: pb.changeCount)
    }

    /// Files that are there, as 拷贝 in Finder puts them.
    static func copyFiles(_ files: [URL]) {
        board.clearContents()
        guard board.writeObjects(files.map { $0 as NSURL }) else {
            preconditionFailure("the pasteboard refused the files")
        }
    }

    /// Marked for clipboard managers not to keep or show (nspasteboard.org).
    static func copyPassword(_ password: String) {
        board.clearContents()
        guard board.setString(password, forType: .string),
              board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) else {
            preconditionFailure("the pasteboard refused the password")
        }
    }

    /// The items of the archive `session` shows on the pasteboard, if it
    /// holds what 拷贝 put there from that archive.
    static func paths(of session: ArchiveSession) -> [String]? {
        guard let o = owner, o.changeCount == board.changeCount, o.session === session,
              o.level == session.current?.key else { return nil }
        return o.paths
    }

    private static let fileURLsOnly: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]

    /// Something to paste: files, or items of an archive.
    static var hasFiles: Bool {
        board.canReadObject(forClasses: [NSURL.self], options: fileURLsOnly)
    }

    /// The files on the pasteboard. Items copied from another archive window
    /// are extracted now, as pasting them in Finder would.
    static func fileURLs() -> [URL] {
        board.readObjects(forClasses: [NSURL.self], options: fileURLsOnly) as? [URL] ?? []
    }

    /// At quit an app is asked for all the data it promised: every copied
    /// item would be extracted then. What this app put there is cleared.
    static func relinquish() {
        guard let o = owner, o.changeCount == board.changeCount else { return }
        board.clearContents()
        owner = nil
    }
}
