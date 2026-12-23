import AppKit
import UniformTypeIdentifiers

/// State of one archive window: what is shown, and the extract flow.
@MainActor
final class ArchiveSession: ObservableObject {
    /// One archive in the navigation stack (the opened file, then any
    /// nested archives entered like folders).
    struct Level {
        let url: URL
        /// Path of this archive inside the level above; "" for the opened file.
        var pathInParent = ""
        /// Where its edits are kept (`drafts`): the paths of the nested
        /// archives down to it, joined by U+0001; "" for the opened file.
        var key = ""
        /// The entry of the level above it was read from; nil for the
        /// opened file and for a file added there and not yet saved.
        var origin: UInt32?
        /// What it was read from, whatever it is called now: the entry
        /// numbers down to it, each prefixed by "/"; "" for the opened file,
        /// nil for one read from a file added and not yet saved.
        var identity: String?
        /// Its file name; a nested archive's follows a rename in the level above.
        var title: String
        let handle: ArchiveHandle
        var info: ArchiveInfo
        var tree: Tree
        var password: String?
        /// `password` came out of 密码本, not from the user.
        var fromBook = false
        /// Set when it is a disk image.
        var disk: OpenedDisk?
        /// Holds what was found in a damaged archive (`salvage`).
        var salvaged = false
        var folder: String = ""
    }

    /// The workspace has Finder's four views; the mini window has list and
    /// icons, too narrow for columns, with Quick Look in place of a gallery.
    /// Both have the layout of a disk image that comes with one.
    enum ViewMode: String, CaseIterable {
        // In Finder's order, which the workspace's toolbar follows.
        case icons, list, columns, gallery, layout

        /// How the mini window shows this mode; the mode saved is kept.
        var inMiniWindow: ViewMode {
            switch self {
            case .list, .columns: .list
            case .icons, .gallery: .icons
            case .layout: .layout
            }
        }

        /// A window with two icons in it.
        static let layoutSymbol = "macwindow.on.rectangle"
    }

    /// A place in the archive for 返回 and 前进: the nested archives
    /// entered (each by its path in the one above) and the folder shown.
    struct Location: Equatable {
        var nested: [String]
        var folder: String
    }

    struct Problem: Equatable {
        var title: String
        var message: String?
        var detail: String?
        /// The open archive died with the engine service: dismissing closes
        /// the window, since every action in it would fail the same way.
        var closesWindow = false
        /// 找回文件 is offered.
        var canSalvage = false
        /// Shown instead of `message` while the window waits for the rest
        /// of the archive (`waitForRest`).
        var waitingMessage: String?
    }

    enum Phase: Equatable {
        case loading
        case browsing
        /// `wrong`: the last password was rejected.
        case password(wrong: Bool)
        case extracting(Double)
        /// Writing the edited archive; the progress of that.
        case saving(Double)
        case testing(Double)
        /// 测试 is done, for the archive of this name.
        case tested(TestResult, name: String)
        /// Extracted from the archive of this name, which is damaged.
        case extractedPartly(ExtractResult, name: String)
        /// Comparing what was extracted with the folder it is merged into,
        /// or putting it there.
        case merging
        /// Merging: these files are there with other contents.
        case mergeClash([Merge.Clash])
        /// Looking for the files still whole in a damaged archive.
        case salvaging(Double)
        /// So many were found; those of the names given were not. `stopped`,
        /// `unsure`: see `SalvageResult`.
        case salvaged(Int, lost: [String], stopped: Bool, unsure: Bool, nameless: Bool)
        /// A file of unknown size would leave less than `Engine.spaceFloor`
        /// free; the extraction waits for an answer. `progress` is where it stopped.
        case lowSpace(free: UInt64, progress: Double)
        /// The extracted item's name already exists at the destination.
        case conflict(String)
        /// Files whose names are the same or differ only in case; the detail names them.
        case caseCollision(String)
        /// A disk image's license, to be agreed to before it opens.
        case license(DiskLicense)
        /// Copying an app to 应用程序, or fonts to the fonts folder.
        case installing(Double)
        /// The copy to be replaced is running.
        case appRunning(DiskApp)
        /// macOS keeps this app from changing other apps (隐私与安全性 › App 管理).
        case installDenied(DiskApp)
        /// Installed. `ejected`: and the disk image is ejected.
        case installed(DiskApp, ejected: Bool)
        /// So many fonts installed.
        case installedFonts(Int)
        /// The package holds the same fonts in several versions.
        /// `chosen` are the places of those to install.
        case choosingFonts([FontInstall.Version], chosen: Set<Int>)
        /// Installed, but something (`by`, when known) keeps the image from being ejected.
        case ejectBusy(DiskApp, by: String?)
        case problem(Problem)
    }

    struct Crumb: Hashable {
        let title: String
        let level: Int
        let folder: String
    }

    /// Changed only by `relocate`, the title menu's 重新命名 and 移到.
    @Published private(set) var archiveURL: URL
    @Published private(set) var levels: [Level] = [] {
        didSet {
            AppState.shared.refresh()
            for l in levels { if let id = l.identity, !id.isEmpty { opened[id] = l } }
            // A copy saved while its archive was not shown is offered there.
            if oldValue.last?.key != levels.last?.key, !openedCopies.isEmpty {
                DispatchQueue.main.async { [weak self] in self?.openedCopiesChanged() }
            }
        }
    }
    /// Every nested archive entered since the archive was last read, by
    /// `identity`, as last shown: saving writes the edited ones whether
    /// shown or not, and entering one again reads it from here. Not by
    /// path: a path may name another entry after a rename.
    private var opened: [String: Level] = [:]

    /// The key of the archive at `path` in the one whose key is `parent`.
    private static func key(_ path: String, in parent: String) -> String {
        parent.isEmpty ? path : parent + "\u{1}" + path
    }

    /// The key of the archive that holds the one at `key`; nil for the opened file.
    private static func parentKey(of key: String) -> String? {
        guard !key.isEmpty else { return nil }
        guard let r = key.range(of: "\u{1}", options: .backwards) else { return "" }
        return String(key[..<r.lowerBound])
    }

    /// The level of the archive at `key` as the drafts now place it:
    /// shown, or entered before (found through the entry each path names
    /// now); nil if never entered.
    private func level(at key: String) -> Level? {
        if let l = levels.first(where: { $0.key == key }) { return l }
        guard var l = levels.first else { return nil }
        var k = ""
        for path in key.components(separatedBy: "\u{1}") {
            guard let item = items(of: l).first(where: { $0.path == path && !$0.isDir }), item.source == nil,
                  let i = item.entryIndex, let id = l.identity else { return nil }
            k = Self.key(path, in: k)
            guard var next = levels.first(where: { $0.key == k }) ?? opened[id + "/\(i)"] else { return nil }
            next.key = k
            next.pathInParent = path
            next.title = (path as NSString).lastPathComponent
            l = next
        }
        return l
    }
    @Published private(set) var phase: Phase = .loading {
        didSet {
            AppState.shared.refresh()
            // A copy saved while a card was up is offered now.
            if case .browsing = phase, !openedCopies.isEmpty, oldValue != phase {
                DispatchQueue.main.async { [weak self] in self?.openedCopiesChanged() }
            }
        }
    }

    /// The names can be re-read in another encoding: only while the list
    /// is shown. During an extraction the engine holds this archive, so a
    /// re-read would wait for it to finish, blocking the window.
    var canChangeEncoding: Bool {
        guard encoding != nil, case .browsing = phase, let key = current?.key else { return false }
        // Edits name items as read in the encoding now: re-read, they
        // would name nothing, and so would one redone.
        return !undoManager.canRedo && !drafts.keys.contains { $0 == key || key.isEmpty || $0.hasPrefix(key + "\u{1}") }
    }
    @Published var selection: Set<String> = [] {
        didSet {
            if selection.isEmpty {
                cursor = nil
                anchor = nil
            }
            // 删除 and 重命名 follow the selection.
            if selection.isEmpty != oldValue.isEmpty || selection.count == 1 || oldValue.count == 1 {
                AppState.shared.refresh()
            }
        }
    }
    /// Row the keyboard moves from: the last one clicked or reached by an
    /// arrow key. The list scrolls to keep it visible.
    @Published var cursor: String?
    /// Row a shift-extended selection grows from.
    var anchor: String?
    /// Row hit by the previous click, to tell a real double click apart.
    var lastClicked: String?
    /// Letters typed to find a name, and when the last one was.
    var typing: (text: String, at: Date) = ("", .distantPast)
    @Published private(set) var viewMode: ViewMode = .list {
        didSet { AppState.shared.refresh() }
    }
    /// The order of the items, in every view.
    @Published var sort = SortOrder() {
        didSet { AppState.shared.refresh() }
    }
    /// Size of the opened file, shown before its contents are known;
    /// nil if the file cannot be inspected (opening it will then report why).
    let fileSize: UInt64?

    var onClose: (() -> Void)?

    // 记住密码 (opened file only, not nested archives)
    /// The 记住密码 checkbox beside the password field.
    @Published var rememberPassword = false
    /// The archive's content fingerprint (PasswordStore), once read.
    private var fingerprint: String?
    /// A password the keychain had for this archive, not yet proven: when
    /// it fails, the user is asked as if there had been none.
    private var storedPassword: String?
    /// A password typed with 记住密码 on, saved once it proves right.
    private var unsavedPassword: String?
    /// Saving a password failed after the work it was for succeeded:
    /// shown instead of closing.
    private var pendingProblem: Problem?
    /// Set by the mini window: 展开为完整窗口 hands this session to a workspace.
    var onExpand: (() -> Void)?
    /// The mini window is done once its extraction is; the workspace stays
    /// open for more (the result is still selected in Finder).
    var closesAfterExtract = true
    /// Set by a batch queue: the placed result goes to it, which reports
    /// all of its results at once, instead of to Finder or a notification.
    var onExtracted: ((URL) -> Void)?
    /// Where a shortcut extracts to; nil for the place chosen in 设置.
    var destination: URL?

    private enum Pending {
        /// `dest`: a folder the user chose (解压到…); nil for the usual place.
        case extract(Recipe, renameCaseCollisions: Bool, dest: URL?)
        /// The archive hides its file names until a password is given.
        case openThenExtractAll
        /// An encrypted disk image, opened to be looked at.
        case open
        /// An archive inside the one shown, copied to `url`, that needs a
        /// password to be read at all.
        case openNested(url: URL, node: Node, from: Location?)
        /// 安装 of what is in the archive.
        case install
        /// Saving the edits needs the password; `to` as for `save(to:)`.
        case save(to: URL?)
        /// 存储为… made anew needs the password to read every file.
        case saveAs(SaveAsPlan)
        /// 测试压缩包 reads every file.
        case test
    }

    /// The password asked for now is for saving the edits.
    var isPasswordForSave: Bool {
        switch pending {
        case .save, .saveAs: return true
        default: return false
        }
    }

    /// The password asked for only opens the file.
    var isPasswordToOpen: Bool {
        switch pending {
        case .open, .openNested: return true
        default: return false
        }
    }

    /// The password asked for is for installing.
    var isPasswordToInstall: Bool {
        if case .install = pending { return true }
        return false
    }

    /// The password asked for is for testing.
    var isPasswordToTest: Bool {
        if case .test = pending { return true }
        return false
    }

    /// 记住密码 is offered: for the opened file only.
    var canRememberPassword: Bool {
        if case .openNested = pending { return false }
        return levels.count <= 1
    }

    /// The app is copied; putting it in place and ejecting are not called off.
    var isPlacingApp: Bool {
        if case .installing(let p) = phase { return p >= 1 }
        return false
    }

    /// The archive the password asked for is of: it may be one inside the opened file.
    var passwordName: String {
        if case .openNested(_, let node, _) = pending { return node.name }
        return current?.title ?? displayName
    }

    /// The password asked for is the one the opened file has now, wanted
    /// right after another was chosen (设置密码…, or 存储为…'s panel).
    var asksForCurrentPassword: Bool {
        switch pending {
        case .saveAs: return true
        case .save: return protection != nil && levels.count == 1
        default: return false
        }
    }

    private var pending: Pending?
    private var sink: ProgressSink?
    private var placement: Placement.Pending?
    /// Set when the finished extraction should move the archive to the Trash.
    private var trashAfter = false
    /// The damage met by the extraction being placed, and the name of the
    /// archive it is in.
    private var damage: (result: ExtractResult, name: String)?
    /// What was extracted from it, not shown in Finder yet.
    private var untold: URL?
    /// Hidden folder of the extraction in progress or awaiting placement.
    private var activeStaging: URL?
    private let extractImmediately: Bool

    // MARK: Editing state

    /// Each archive edited and not yet saved, by its level's `key`: every
    /// item, kept or added. An archive as saved has none.
    @Published private(set) var drafts: [String: [TreeItem]] = [:] {
        didSet { AppState.shared.refresh() }
    }
    /// Bumped whenever an edit changes the items shown in place, so the
    /// lists, which otherwise reload only on moving elsewhere, reload.
    @Published private(set) var revision = 0
    /// 撤销 and 重做 of edits; the workspace window hands it to AppKit.
    /// Each edit is a step of its own (see `change`), not whatever one
    /// event happened to do.
    let undoManager: UndoManager = {
        let u = UndoManager()
        u.groupsByEvent = false
        return u
    }()
    /// The archive file as it was read. An edit is saved over it only if it
    /// is still that file: one changed elsewhere since would be lost.
    private var openedStamp: Result<FileStamp, Error>?

    struct FileStamp: Equatable {
        let size: UInt64
        let modified: Date
        let inode: UInt64

        init(_ url: URL) throws {
            let a = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let size = (a[.size] as? NSNumber)?.uint64Value, let modified = a[.modificationDate] as? Date,
                  let inode = (a[.systemFileNumber] as? NSNumber)?.uint64Value else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
            self.size = size
            self.modified = modified
            self.inode = inode
        }
    }

    init(url: URL, extractImmediately: Bool) {
        archiveURL = url
        self.extractImmediately = extractImmediately
        fileSize = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.uint64Value
    }

    // MARK: - Derived state

    var current: Level? { levels.last }

    /// What the list shows: the current folder, or what the search found
    /// anywhere in the current archive.
    var items: [Node] {
        guard let l = current else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespaces)
        if query.isEmpty { return items(in: l.folder) }
        let found = l.tree.search(query)
        return sort == SortOrder() ? found : sort.sorted(found)
    }

    /// A folder's items in the order chosen. The tree has them by name; for
    /// another order they are sorted once, not on every redraw.
    func items(in folder: String) -> [Node] {
        guard let l = current else { return [] }
        if sort == SortOrder() { return l.tree.items(in: folder) }
        let listing = Listing(level: levels.count, key: l.key, encoding: encoding?.current, revision: revision, sort: sort)
        if listing != sortedListing { (sortedListing, sortedItems) = (listing, [:]) }
        if let known = sortedItems[folder] { return known }
        let nodes = sort.sorted(l.tree.items(in: folder))
        sortedItems[folder] = nodes
        return nodes
    }

    private struct Listing: Equatable {
        let level: Int
        let key: String?
        let encoding: String?
        let revision: Int
        let sort: SortOrder
    }
    private var sortedListing: Listing?
    private var sortedItems: [String: [Node]] = [:]

    /// Column view: the folders opened to the right of the folder shown,
    /// each inside the one before. A trail left from another folder is
    /// ignored (see `columnFolders`) and comes back with that folder.
    @Published var columnTrail: [String] = []

    /// The folders column view shows, the folder of the location first.
    var columnFolders: [String] {
        guard let l = current else { return [] }
        var out = [l.folder]
        for f in columnTrail {
            guard (f as NSString).deletingLastPathComponent == out.last, l.tree.node(at: f)?.isDir == true else { break }
            out.append(f)
        }
        return out
    }

    /// Folders shown open in the list views, under the level they belong to
    /// (see `expansionKey`): what a disclosure triangle toggles.
    @Published private(set) var expanded: Set<String> = []

    /// One line of a list view: a node, and how deep below the folder shown
    /// it sits (0 for the folder's own items and for search results).
    struct Row: Identifiable {
        let node: Node
        let depth: Int
        var id: String { node.path }
    }

    /// The list views' lines: the folder's items with the contents of each
    /// open folder below it, or the search results as they are.
    var listRows: [Row] {
        guard let l = current else { return [] }
        if isSearching { return items.map { Row(node: $0, depth: 0) } }
        var out: [Row] = []
        func add(_ folder: String, _ depth: Int) {
            for n in items(in: folder) {
                out.append(Row(node: n, depth: depth))
                if n.isDir && isExpanded(n) { add(n.path, depth + 1) }
            }
        }
        add(l.folder, 0)
        return out
    }

    /// What the arrow keys and shift-clicks move through: the list's lines
    /// in list view, the folder's items in icon view.
    var visibleNodes: [Node] {
        shownMode.inMiniWindow == .list ? listRows.map(\.node) : items
    }

    func isExpanded(_ node: Node) -> Bool {
        guard let key = expansionKey(node.path) else { return false }
        return expanded.contains(key)
    }

    /// Opens or closes a folder in the list; `all` does the same to every
    /// folder inside it, as an Option-click on Finder's triangle does.
    func setExpanded(_ node: Node, _ open: Bool, all: Bool = false) {
        guard node.isDir, let tree = current?.tree else { return }
        var folders = [node.path]
        if all {
            var i = 0
            while i < folders.count {
                folders += tree.items(in: folders[i]).filter(\.isDir).map(\.path)
                i += 1
            }
        }
        let keys = folders.compactMap(expansionKey)
        if open {
            expanded.formUnion(keys)
        } else {
            expanded.subtract(keys)
            // What the folder hides is no longer selected, as in Finder.
            let inside = node.path + "/"
            let hidden = selection.filter { $0.hasPrefix(inside) }
            if !hidden.isEmpty { selection.subtract(hidden) }
            if let c = cursor, c.hasPrefix(inside) { cursor = node.path }
        }
    }

    private func expansionKey(_ path: String) -> String? {
        levelKey.map { $0 + "\u{0}" + path }
    }

    /// The workspace's search field. Any move to another folder clears it.
    @Published var searchText = "" {
        didSet { if searchText != oldValue { selection = [] } }
    }

    var isSearching: Bool { !searchText.trimmingCharacters(in: .whitespaces).isEmpty }

    var displayName: String { archiveURL.lastPathComponent }

    var subtitle: String {
        levels.isEmpty ? fileSize.map(Format.size) ?? "" : countText
    }

    /// The size of all the opened file holds, once read; nil when unknown.
    var contentSize: UInt64? { levels.count > 1 ? levels[0].info.totalSize : totalSize }

    /// How many files, or fonts, the opened file holds.
    var countText: String {
        guard let root = levels.first else { return "" }
        let fonts = root.tree.fontPackage.count
        return fonts > 0 ? Format.fonts(fonts) : Format.files(root.tree.fileCount)
    }

    /// Sum of the file sizes of the archive shown, edits included; nil
    /// when any is unknown.
    var totalSize: UInt64? {
        guard let l = current else { return nil }
        guard let draft = drafts[l.key] else { return l.info.totalSize }
        let sizes = draft.filter { !$0.isDir }.map(\.size)
        return sizes.contains(nil) ? nil : sizes.compactMap { $0 }.reduce(0, +)
    }

    var crumbs: [Crumb] {
        var out: [Crumb] = []
        for (i, l) in levels.enumerated() {
            out.append(Crumb(title: i == 0 ? Placement.baseName(of: archiveURL) : l.title, level: i, folder: ""))
            var path = ""
            for comp in l.folder.split(separator: "/") {
                path = path.isEmpty ? String(comp) : path + "/" + comp
                out.append(Crumb(title: String(comp), level: i, folder: path))
            }
        }
        return out
    }

    var isAtRoot: Bool { levels.count <= 1 && (current?.folder ?? "").isEmpty }

    /// Whether `node`'s data is encrypted with a password not given yet:
    /// what needs no password can be read without asking.
    func needsPassword(for node: Node) -> Bool {
        guard let l = current, l.password == nil, let i = node.entryIndex else { return false }
        guard let entry = l.info.entries.first(where: { $0.index == i }) else {
            preconditionFailure("\(node.path) names entry \(i), which the archive does not list")
        }
        return entry.encrypted
    }

    var canGoUp: Bool {
        if case .browsing = phase { return !isAtRoot }
        return false
    }

    var encoding: EncodingInfo? { current?.info.encoding }

    func icon(for node: Node) -> NSImage {
        current?.disk?.image?.icon(at: node.path) ?? Icons.forEntry(name: node.name, isDir: node.isDir)
    }

    /// The selection, in the list's order. Looked up by path: scanning a
    /// folder of tens of thousands of files on every redraw shows.
    var selectedNodes: [Node] {
        guard let tree = current?.tree else { return [] }
        return selection.compactMap { tree.node(at: $0) }.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    // MARK: - Opening

    func load() {
        // The first part may have arrived since (see `waitForRest`).
        let url = SplitArchive.whole(archiveURL)
        if url != archiveURL { archiveURL = url }
        Task.detached(priority: .userInitiated) {
            // A remembered password opens it straight away. A keychain error
            // must not keep the archive from opening: it is logged, and the
            // password is asked for as if none had been remembered.
            var fingerprint: String?
            var stored: String?
            do {
                let fp = try PasswordStore.fingerprint(of: url)
                fingerprint = fp
                stored = try PasswordStore.password(for: fp)
            } catch {
                NSLog("Oru: no remembered password for %@: %@", url.path, String(describing: error))
            }
            let (fp, pw) = (fingerprint, stored)
            // Read before the archive: a change after this one is caught at saving.
            let stamp = Result { try FileStamp(url) }
            await MainActor.run {
                self.openedStamp = stamp
                self.fingerprint = fp
                self.storedPassword = pw
                self.read(password: pw, tryingBook: true)
            }
        }
    }

    /// Opens the file with `password`, if it needs one, and `tryingBook`
    /// with those of 密码本: not once the user has typed one.
    private func read(password: String?, agreed: Bool = false, tryingBook: Bool = false) {
        phase = .loading
        let url = archiveURL
        let mount = !extractImmediately
        Task.detached(priority: .userInitiated) {
            let open = tryingBook ? Self.openFileTryingBook : Self.openFile
            let r = Result { try open(url, password, agreed, mount) }
            await MainActor.run { self.didOpen(r, title: url.lastPathComponent, url: url, password: password) }
        }
    }

    private struct Opened {
        let handle: ArchiveHandle
        let info: ArchiveInfo
        let disk: OpenedDisk?
        /// What it was opened with, or what its files will be read with.
        let password: String?
        /// `password` came out of 密码本.
        var fromBook = false
        var salvaged = false
    }

    /// Opens an archive with `password`, or when that is missing or wrong
    /// with one from 密码本.
    nonisolated private static func openFileTryingBook(_ url: URL, password: String?, agreed: Bool, mount: Bool) throws -> Opened {
        let opened: Opened
        do {
            opened = try openFile(url, password: password, agreed: agreed, mount: mount)
        } catch let e as EngineError where e.kind == .needPassword || e.kind == .wrongPassword {
            let book = passwordsInBook(for: url)
            if DiskImage.isDiskImage(url) {
                guard let found = try DiskImage.fitting(url, passwords: book) else { throw e }
                var opened = try openFile(url, password: found, agreed: agreed, mount: mount)
                opened.fromBook = true
                return opened
            }
            for candidate in book {
                do {
                    var found = try openFile(url, password: candidate, agreed: agreed, mount: mount)
                    found.fromBook = true
                    return found
                } catch let wrong as EngineError where wrong.kind == .wrongPassword {
                    continue
                }
            }
            throw e
        }
        guard opened.password == nil, opened.info.needsPassword else { return opened }
        let book = passwordsInBook(for: url)
        guard !book.isEmpty else { return opened }
        do {
            guard let found = try Engine.fitting(opened.handle, passwords: book) else { return opened }
            return Opened(handle: opened.handle, info: opened.info, disk: opened.disk, password: found, fromBook: true)
        } catch {
            // The archive is open and can be looked at: its password is
            // asked for when it is needed, as if none in the book fitted.
            NSLog("Oru: could not try the password book on %@: %@", url.path, String(describing: error))
            return opened
        }
    }

    /// A keychain error must not keep the archive from opening: it is
    /// logged, and the password is asked for as if the book were empty.
    nonisolated private static func passwordsInBook(for url: URL) -> [String] {
        do {
            return try PasswordBook.read().map(\.password)
        } catch {
            NSLog("Oru: could not read the password book for %@: %@", url.path, String(describing: error))
            return []
        }
    }

    /// Opens an archive; a disk image also as one: `agreed` to its
    /// license, and with `mount` ready to show its window and install from.
    nonisolated private static func openFile(_ url: URL, password: String?, agreed: Bool, mount: Bool) throws -> Opened {
        guard DiskImage.isDiskImage(url) else {
            let (h, info) = try openParts(url, password: password)
            return Opened(handle: h, info: info, disk: nil, password: password)
        }
        if try DiskImage.isEncrypted(url) {
            guard let password else { throw EngineError(.needPassword) }
            let image: AttachedImage
            do {
                image = try AttachedImage(url, password: password, agreed: agreed)
            } catch is LicenseNotAgreed {
                guard let license = try DiskLicense.read(url, password: password) else {
                    throw EngineError(.other, "the system asks to agree to a license that the image does not have")
                }
                throw LicenseNeeded(license: license, password: password)
            }
            let (h, info) = try Engine.open(url, password: nil, image: image)
            // Its password unlocks all of it: its files need none.
            return Opened(handle: h, info: info, disk: try OpenedDisk(image), password: nil)
        }
        if !agreed, let license = try DiskLicense.read(url) { throw LicenseNeeded(license: license, password: nil) }
        let (h, info) = try Engine.open(url, password: nil)
        guard mount else { return Opened(handle: h, info: info, disk: OpenedDisk(), password: nil) }
        do {
            return Opened(handle: h, info: info, disk: try OpenedDisk(AttachedImage(url, agreed: agreed)), password: nil)
        } catch {
            // The engine reads what the system will not mount: it can be
            // looked at and extracted, and installing says why it cannot be done.
            NSLog("Oru: %@ could not be mounted: %@", url.path, String(describing: error))
            return Opened(handle: h, info: info, disk: OpenedDisk(failure: String(describing: error)), password: nil)
        }
    }

    /// Opens an archive that may be split into parts.
    nonisolated private static func openParts(_ url: URL, password: String?) throws -> (ArchiveHandle, ArchiveInfo) {
        if let linked = try SplitArchive.linked(url) {
            do {
                return try Engine.open(linked, password: password)
            } catch let e as EngineError where e.kind == .missingVolume {
                throw EngineError(.missingVolume, e.detail.map { SplitArchive.pieceName($0, of: url) })
            }
        }
        do {
            return try Engine.open(url, password: password)
        } catch let e as EngineError where [.unsupported, .truncated, .other, .missingVolume].contains(e.kind) {
            // A later part, not to be read without the first.
            guard let first = SplitArchive.first(of: url), !Placement.exists(first) else { throw e }
            throw EngineError(.missingVolume, first.lastPathComponent)
        }
    }

    /// What opens once the license shown is agreed to.
    private var afterLicense: (() -> Void)?

    /// 同意.
    func agreeToLicense() {
        guard case .license = phase, let open = afterLicense else { return }
        afterLicense = nil
        open()
    }

    /// The remembered password failed: it is removed from the keychain, so
    /// it is not tried again. Failing to remove it costs only that retry
    /// next time, so it is logged rather than put before the user.
    private func forgetStored() {
        storedPassword = nil
        guard let fp = fingerprint else { return }
        do {
            try PasswordStore.forget(fp)
        } catch {
            NSLog("Oru: could not forget the password for %@: %@", archiveURL.path, String(describing: error))
        }
    }

    /// Saves the password just proven right, if 记住密码 was on for it.
    private func rememberIfAsked(_ proven: String?) {
        guard let pw = proven, pw == unsavedPassword, let fp = fingerprint else { return }
        unsavedPassword = nil
        do {
            switch Preferences.rememberIn {
            case .archive:
                try PasswordStore.save(pw, for: fp, archiveName: displayName)
                storedPassword = pw
            case .book:
                try PasswordBook.shared.add(pw, note: (displayName as NSString).deletingPathExtension)
            }
        } catch {
            pendingProblem = Problem(title: String(localized: "Can’t remember the password for \(Format.quoted(displayName))"), message: nil,
                                     detail: String(describing: error))
        }
    }

    private func didOpen(_ result: Result<Opened, Error>, title: String, url: URL, password: String?) {
        switch result {
        case .success(let opened):
            let info = opened.info
            let level = Level(url: url, identity: "", title: title, handle: opened.handle, info: info, tree: Tree(entries: info.entries),
                              password: opened.password, fromBook: opened.fromBook, disk: opened.disk, salvaged: opened.salvaged)
            // The book's opened it where the remembered one no longer did.
            if opened.fromBook, storedPassword != nil { forgetStored() }
            levels.append(level)
            selection = []
            // A typed password reaches opening only when the names needed
            // it, so opening proves it.
            if levels.count == 1 { rememberIfAsked(password) }
            if levels.count == 1 {
                // One only extracted was not opened, and may go to the Trash.
                if !extractImmediately { AppState.shared.opened(archiveURL) }
                chooseViewMode(for: level)
            }
            phase = .browsing
            if case .openThenExtractAll = pending {
                pending = nil
                extractAll()
            } else if case .open = pending {
                pending = nil
            } else if levels.count == 1 && extractImmediately && !opened.salvaged && info.encoding?.unsure != true {
                extractAll()
            } else if !extractImmediately, !opened.salvaged, info.encoding?.unsure != true {
                unwrap()
            }
        case .failure(let needed as LicenseNeeded):
            afterLicense = { [weak self] in self?.read(password: needed.password, agreed: true) }
            licenseName = title
            phase = .license(needed.license)
        case .failure(let error as EngineError) where error.kind == .needPassword && levels.isEmpty:
            pending = opensToLook ? .open : .openThenExtractAll
            phase = .password(wrong: false)
        case .failure(let error as EngineError) where error.kind == .wrongPassword && levels.isEmpty:
            pending = opensToLook ? .open : .openThenExtractAll
            // A remembered password that no longer fits is not the user's mistake.
            let remembered = password != nil && password == storedPassword
            if remembered { forgetStored() }
            phase = .password(wrong: !remembered)
        case .failure(let error):
            offerSalvage(of: url, name: title, after: error) { [weak self] r in
                self?.didOpen(r, title: title, url: url, password: nil)
            }
            waitForRest(after: error)
        }
    }

    private func chooseViewMode(for level: Level) {
        if let saved = Preferences.viewMode(for: archiveURL), let m = ViewMode(rawValue: saved) {
            viewMode = m
        } else {
            viewMode = level.disk?.layout != nil ? .layout : level.tree.isMostlyImages ? .icons : .list
        }
    }

    /// The archive just opened is being left for the one it only wraps.
    private var unwrapping = false
    /// A larger one is not entered unasked: it is copied out first, and
    /// this much takes a second or two.
    private static let unwrapLimit: UInt64 = 300 << 20

    /// Goes on into the archive that the one just opened only wraps.
    private func unwrap() {
        guard let l = current, l.disk == nil, let node = l.tree.wrapped, let size = node.size, size <= Self.unwrapLimit,
              !needsPassword(for: node) else { return }
        unwrapping = true
        enterNested(node, from: location)
    }

    // MARK: - Archives still arriving

    private var waiting: Task<Void, Never>?

    /// The archive did not open, maybe because it is still being
    /// downloaded, or because a part is missing: once its files change and
    /// then stay as they are for a moment, it is opened again.
    private func waitForRest(after error: Error) {
        guard levels.isEmpty, case .problem(var problem) = phase, let kind = (error as? EngineError)?.kind else { return }
        switch kind {
        case .truncated:
            problem.waitingMessage = String(localized: "The archive is incomplete. If it’s still downloading, it opens when the download is done.")
        case .missingVolume:
            problem.waitingMessage = String(localized: "Put it in the folder with the other parts to continue.")
        case .unsupported, .other:
            // Rarely a download, so nothing is said of one: a part of an
            // archive, or a file of its full size not yet filled.
            break
        default:
            return
        }
        phase = .problem(problem)
        waiting?.cancel()
        let url = archiveURL
        waiting = Task { [weak self] in
            var failed: [String: FileStamp]?
            var last: [String: FileStamp]?
            while true {
                let now: [String: FileStamp]
                do {
                    now = try await Task.detached { try Self.partStamps(of: url) }.value
                } catch {
                    // Deleted, or its disk is gone: there is nothing to wait for.
                    NSLog("Oru: no longer waiting for %@: %@", url.path, String(describing: error))
                    return
                }
                guard !Task.isCancelled, let self, case .problem = self.phase else { return }
                if failed == nil { failed = now }
                if now != failed, now == last {
                    self.waiting = nil
                    self.load()
                    return
                }
                last = now
                do { try await Task.sleep(for: .seconds(1.5)) } catch { return }  // cancelled
            }
        }
    }

    /// The files beside `url` that go by its name: the other parts, and
    /// what a downloader keeps while it is at work.
    nonisolated private static func partStamps(of url: URL) throws -> [String: FileStamp] {
        let name = url.lastPathComponent
        let stem = name.replacingOccurrences(of: #"\.(part\d+\.(tar\.)?[^.]+|[^.]+)$"#, with: "", options: [.regularExpression, .caseInsensitive]) + "."
        let folder = url.deletingLastPathComponent()
        var out = [name: try FileStamp(url)]
        for n in try FileManager.default.contentsOfDirectory(atPath: folder.path) where n != name && n.hasPrefix(stem) {
            do {
                out[n] = try FileStamp(folder.appendingPathComponent(n))
            } catch let e as CocoaError where e.code == .fileReadNoSuchFile {
                // Renamed or removed since it was listed, as at the end of a download.
                continue
            }
        }
        return out
    }

    // MARK: - Disguised files

    /// Shows the next disguised file in its folder.
    func showDisguised() {
        guard let l = current, let next = l.tree.disguised.first(where: { $0.path > (selection.first ?? "") }) ?? l.tree.disguised.first else { return }
        remember()
        levels[levels.count - 1].folder = next.parent
        searchText = ""
        selection = [next.path]
    }

    /// Its password shows a disk image, to install from or look into, where
    /// any other archive is then extracted.
    private var opensToLook: Bool { DiskImage.isDiskImage(archiveURL) && !extractImmediately }

    // MARK: - Navigation

    func open(_ node: Node) {
        if node.isDir {
            remember()
            guard var l = levels.popLast() else { return }
            l.folder = node.path
            levels.append(l)
            searchText = ""
            selection = []
        } else if node.isArchive {
            enterNested(node, from: location)
        } else {
            openWithDefaultApp(node)
        }
    }

    /// Arrow keys: moves the cursor `step` rows (tiles) of `list` and selects
    /// it, or with `extend` selects everything from the anchor to it.
    func moveSelection(by step: Int, extend: Bool, in list: [Node]) {
        guard !list.isEmpty else { return }
        let here = cursor.flatMap { c in list.firstIndex { $0.path == c } }
        let target: Int
        if let here {
            target = min(max(here + step, 0), list.count - 1)
        } else {
            // Nothing chosen yet: down starts at the top, up at the bottom.
            target = step > 0 ? 0 : list.count - 1
        }
        let path = list[target].path
        if extend, let from = (anchor ?? cursor).flatMap({ a in list.firstIndex { $0.path == a } }) {
            selection = Set(list[min(from, target)...max(from, target)].map(\.path))
        } else {
            selection = [path]
            anchor = path
        }
        cursor = path
    }

    /// ⌘↓: opens the row under the cursor, as a click on it would.
    func openCursor() {
        guard let c = cursor, let node = visibleNodes.first(where: { $0.path == c }) else { return }
        open(node)
    }

    /// ⌘↑: back to the enclosing folder or archive.
    func goUp() {
        let path = crumbs
        guard path.count >= 2 else { return }
        go(to: path[path.count - 2])
    }

    func go(to crumb: Crumb) {
        guard crumb.level < levels.count else { return }
        remember()
        levels.removeLast(levels.count - 1 - crumb.level)
        levels[crumb.level].folder = crumb.folder
        searchText = ""
        selection = []
    }

    func setViewMode(_ m: ViewMode) {
        if viewMode == .columns && m != .columns { showColumnSelectionFolder() }
        viewMode = m
        Preferences.setViewMode(m.rawValue, for: archiveURL)
    }

    /// Leaving column view, the folder of the item chosen in the last
    /// column becomes the one shown, keeping it chosen, as Finder does.
    private func showColumnSelectionFolder() {
        guard !isSearching, let l = current, let chosen = cursor.flatMap(l.tree.node(at:)),
              chosen.parent != l.folder, columnFolders.contains(chosen.parent) else { return }
        remember()
        levels[levels.count - 1].folder = chosen.parent
    }

    // MARK: - History

    @Published private(set) var backStack: [Location] = [] {
        didSet { AppState.shared.refresh() }
    }
    @Published private(set) var forwardStack: [Location] = [] {
        didSet { AppState.shared.refresh() }
    }
    /// Where 前进 or 返回 is headed while a nested archive on the way reopens.
    private var heading: Location?
    /// Saving needs the password of the archive being entered: asked when
    /// it is shown.
    private var passwordOnArrival = false
    /// Where the window was when 存储 was chosen, shown again once the
    /// archive is read anew: asking for a password may have gone elsewhere.
    private var saveReturn: Location?
    /// 存储为… made anew with edits: they are saved first, in the archive's
    /// own format, to a temporary file then made anew as this says.
    private var converting: SaveAsPlan?

    var location: Location {
        Location(nested: levels.dropFirst().map(\.pathInParent), folder: current?.folder ?? "")
    }

    var canGoBack: Bool { isBrowsingNow && !backStack.isEmpty }
    var canGoForward: Bool { isBrowsingNow && !forwardStack.isEmpty }

    private var isBrowsingNow: Bool {
        if case .browsing = phase { return true }
        return false
    }

    /// Before the user moves elsewhere: the place to come back to.
    private func remember(_ from: Location? = nil) {
        let here = from ?? location
        guard backStack.last != here else { return }
        backStack.append(here)
        forwardStack = []
    }

    func goBack() {
        guard canGoBack, let target = backStack.popLast() else { return }
        forwardStack.append(location)
        travel(to: target)
    }

    func goForward() {
        guard canGoForward, let target = forwardStack.popLast() else { return }
        backStack.append(location)
        travel(to: target)
    }

    /// Leaves the nested archives `target` is not in, then enters the ones
    /// it is in (reopening each: leaving closed it) and shows its folder.
    private func travel(to target: Location) {
        let here = location.nested
        var shared = 0
        while shared < here.count, shared < target.nested.count, here[shared] == target.nested[shared] { shared += 1 }
        if levels.count > 1 + shared { levels.removeLast(levels.count - 1 - shared) }
        searchText = ""
        selection = []
        if target.nested.count > shared {
            guard let node = current?.tree.node(at: target.nested[shared]) else {
                preconditionFailure("history names \(target.nested[shared]), which the archive does not hold")
            }
            heading = target
            enterNested(node, from: nil)
        } else if var l = levels.popLast() {
            l.folder = target.folder
            // An undo goes to a folder its step may have taken away.
            while !l.folder.isEmpty && l.tree.node(at: l.folder) == nil {
                l.folder = (l.folder as NSString).deletingLastPathComponent
            }
            levels.append(l)
        }
    }

    /// `from`: where the user was, for 返回; nil while travelling.
    private func enterNested(_ node: Node, from: Location?) {
        guard let l = current else { return }
        // Entered before and still the same entry: read as it was left,
        // with its edits.
        if let id = l.identity, let i = node.entryIndex, node.source == nil, var known = opened[id + "/\(i)"] {
            known.key = Self.key(node.path, in: l.key)
            known.tree = Tree(items: items(of: known))
            known.folder = ""
            known.pathInParent = node.path
            known.title = node.name
            arrive(known, from: from)
            return
        }
        // Encrypted in the archive around it: asked first, as opening a
        // file is; once it is given the window returns to the list.
        if needsPassword(recipe(for: [node], strip: node.parent, in: l).indices) {
            heading = nil
            passwordOnArrival = false
            saveReturn = nil
            converting = nil
            pending = nil
            phase = .password(wrong: false)
            return
        }
        phase = .loading
        materialize([node], from: l) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let urls):
                self.openNested(urls[0], node: node, from: from)
            case .failure(let e):
                self.unwrapping = false
                self.phase = .problem(Self.problem(for: e, name: node.name, archive: self.archiveURL))
            }
        }
    }

    /// The disk image whose license is shown.
    private(set) var licenseName = ""

    private func openNested(_ url: URL, node: Node, from: Location?, password: String? = nil, agreed: Bool = false) {
        phase = .loading
        Task.detached(priority: .userInitiated) {
            // Given one, the user has typed it: the book's did not fit.
            let open = password == nil ? Self.openFileTryingBook : Self.openFile
            let r = Result { try open(url, password, agreed, true) }
            await MainActor.run { self.didOpenNested(r, node: node, url: url, from: from, password: password) }
        }
    }

    private func didOpenNested(_ r: Result<Opened, Error>, node: Node, url: URL, from: Location?, password: String?) {
        let unwrapped = unwrapping
        unwrapping = false
        if unwrapped, staysWrapped(r) {
            phase = .browsing
            return
        }
        switch r {
        case .success(let opened):
            guard let parent = current else { return }
            let info = opened.info
            // A file added and not yet saved has no entry: it is read, not edited.
            let origin = node.source == nil ? node.entryIndex : nil
            let identity = origin.flatMap { i in parent.identity.map { $0 + "/\(i)" } }
            arrive(Level(url: url, pathInParent: node.path, key: Self.key(node.path, in: parent.key), origin: origin,
                         identity: identity, title: node.name, handle: opened.handle, info: info, tree: Tree(entries: info.entries),
                         password: opened.password, fromBook: opened.fromBook, disk: opened.disk, salvaged: opened.salvaged),
                   from: from)
            if unwrapped, let level = current {
                chooseViewMode(for: level)
                if info.encoding?.unsure != true { unwrap() }
            }
        case .failure(let needed as LicenseNeeded):
            afterLicense = { [weak self] in self?.openNested(url, node: node, from: from, password: needed.password, agreed: true) }
            licenseName = node.name
            phase = .license(needed.license)
        case .failure(let e as EngineError) where (e.kind == .needPassword || e.kind == .wrongPassword) && !passwordOnArrival:
            pending = .openNested(url: url, node: node, from: from)
            phase = .password(wrong: e.kind == .wrongPassword)
        case .failure(let e):
            heading = nil
            if passwordOnArrival {
                passwordOnArrival = false
                pending = nil
                saveReturn = nil
                converting = nil
            }
            offerSalvage(of: url, name: node.name, after: e) { [weak self] r in
                self?.didOpenNested(r, node: node, url: url, from: from, password: nil)
            }
        }
    }

    /// The wrapping stays in view: the archive in it did not open, which
    /// is said when the user opens it, or needs a password that a note
    /// beside it may give.
    private func staysWrapped(_ r: Result<Opened, Error>) -> Bool {
        let hasNotes = current.map { $0.tree.fileCount > 1 } ?? false
        switch r {
        case .success(let opened):
            return hasNotes && opened.info.needsPassword && opened.password == nil
        case .failure(is LicenseNeeded):
            return false
        case .failure(let e as EngineError) where e.kind == .needPassword || e.kind == .wrongPassword:
            return hasNotes
        case .failure(let e):
            NSLog("Oru: could not go on into the archive in %@: %@", archiveURL.path, String(describing: e))
            return true
        }
    }

    // MARK: - Finding files in a damaged archive

    /// Starts 找回文件 for the archive that did not open.
    private var salvageAfterProblem: (() -> Void)?

    /// Shows why an archive did not open, with 找回文件 when it is
    /// damaged and can be looked into; `open` then takes what was found.
    private func offerSalvage(of url: URL, name: String, after error: Error, open: @escaping (Result<Opened, Error>) -> Void) {
        var problem = Self.problem(for: error, name: name, archive: archiveURL)
        let damaged = switch (error as? EngineError)?.kind {
        case .truncated, .unsupported, .other: true
        default: false
        }
        problem.canSalvage = damaged && ArchiveFiles.canSalvage(name)
        salvageAfterProblem = problem.canSalvage ? { [weak self] in self?.salvage(url, name: name, open: open) } : nil
        phase = .problem(problem)
    }

    /// 找回文件.
    func salvage() {
        guard case .problem(let p) = phase, p.canSalvage, let start = salvageAfterProblem else { return }
        salvageAfterProblem = nil
        waiting?.cancel()
        start()
    }

    private func salvage(_ url: URL, name: String, open: @escaping (Result<Opened, Error>) -> Void) {
        let sink = ProgressSink { [weak self] p in
            Task { @MainActor in
                guard let self, case .salvaging = self.phase else { return }
                self.phase = .salvaging(p)
            }
        }
        self.sink = sink
        phase = .salvaging(0)
        Task.detached(priority: .userInitiated) {
            let r = Result { try Engine.salvage(url, sink: sink) }
            sink.markFinished()
            await MainActor.run {
                self.sink = nil
                switch r {
                case .success((let handle, let found)):
                    let files = found.info.entries.filter { !$0.isDir }.count
                    guard files > 0 else {
                        let title = found.nameless
                            ? String(localized: "No whole pictures or PDFs were found in \(Format.quoted(name))")
                            : String(localized: "No whole files were found in \(Format.quoted(name))")
                        self.phase = .problem(Problem(title: title, message: nil, detail: nil))
                        return
                    }
                    open(.success(Opened(handle: handle, info: found.info, disk: nil, password: nil, salvaged: true)))
                    if !found.lost.isEmpty || found.stopped {
                        self.phase = .salvaged(files, lost: found.lost, stopped: found.stopped, unsure: found.unsure, nameless: found.nameless)
                    }
                case .failure(let e as EngineError) where e.kind == .cancelled:
                    // With nothing else to show the window has closed (see `cancel`).
                    if !self.levels.isEmpty { self.phase = .browsing }
                case .failure(let e):
                    self.phase = .problem(Self.problem(for: e, name: name, archive: self.archiveURL))
                }
            }
        }
    }

    /// Shows `level`, entered from the one shown, and goes on to where
    /// 前进, 返回 or an undo is headed.
    private func arrive(_ level: Level, from: Location?) {
        if let from { remember(from) }
        levels.append(level)
        searchText = ""
        selection = []
        phase = .browsing
        if let target = heading {
            heading = nil
            travel(to: target)
        }
        // Saving needs this archive's password: asked once it is shown.
        if heading == nil, passwordOnArrival {
            passwordOnArrival = false
            phase = .password(wrong: false)
        }
    }

    // MARK: - Encoding

    /// Re-reads the names off the main thread: the engine may first finish
    /// another call on this archive (a drag-out or a Quick Look copy).
    func setEncoding(_ id: String) {
        guard canChangeEncoding, let l = current else { return }
        phase = .loading
        let handle = l.handle
        thumbnails.hold()
        Task.detached(priority: .userInitiated) {
            let r = Result { try Engine.setEncoding(handle, id: id) }
            await MainActor.run { self.didSetEncoding(r) }
        }
    }

    private func didSetEncoding(_ r: Result<ArchiveInfo, Error>) {
        thumbnails.release()
        // The window closed while the names were re-read.
        guard case .loading = phase, var l = levels.popLast() else { return }
        switch r {
        case .success(let info):
            l.info = info
            l.tree = Tree(entries: info.entries)
            l.folder = ""
            levels.append(l)
            thumbnails.reset()
            selection = []
            // Folder names read differently now: old places no longer exist.
            backStack = []
            forwardStack = []
            phase = .browsing
        case .failure(let error):
            levels.append(l)
            phase = .problem(Self.problem(for: error, name: l.title, archive: self.archiveURL))
        }
    }

    // MARK: - Extracting

    func extractAll() {
        guard let l = current else { return }
        // Edited, everything shown is what there is to extract.
        let recipe = isEditedHere ? recipe(for: l.tree.items(in: ""), strip: "", in: l) : Recipe(indices: nil, strip: "", steps: nil)
        extract(recipe, renameCaseCollisions: false, dest: nil)
    }

    /// `dest`: 解压到… a folder the user chose; nil for the usual place.
    func extractSelected(to dest: URL? = nil) {
        let nodes = selectedNodes
        guard let l = current, !nodes.isEmpty else { return }
        extract(recipe(for: nodes, strip: Node.commonFolder(nodes), in: l), renameCaseCollisions: false, dest: dest)
    }

    /// The user chose to extract after all, numbering the later of each
    /// pair of names that differ only in case.
    func extractRenamingCaseCollisions() {
        guard case .caseCollision = phase, case .extract(let recipe, _, let dest) = pending else { return }
        pending = nil
        extract(recipe, renameCaseCollisions: true, dest: dest)
    }

    private func needsPassword(_ indices: [UInt32]?) -> Bool {
        guard let l = current, l.password == nil, l.info.needsPassword else { return false }
        guard let indices else { return true }
        let set = Set(indices)
        return l.info.entries.contains { set.contains($0.index) && $0.encrypted }
    }

    private func extract(_ recipe: Recipe, renameCaseCollisions: Bool, dest chosen: URL?) {
        guard let l = current else { return }
        // "移到废纸篓" applies only when the opened archive was fully
        // extracted, as saved: never with edits not saved.
        // An archive in it was all of it when nothing else is there.
        let wholeArchive = recipe.indices == nil && !isEdited && !levels.contains(where: \.salvaged)
            && levels.dropLast().allSatisfy { $0.tree.fileCount == 1 }
        if needsPassword(recipe.indices) {
            pending = .extract(recipe, renameCaseCollisions: renameCaseCollisions, dest: chosen)
            phase = .password(wrong: false)
            return
        }
        let dest = chosen ?? destination ?? Preferences.destination(for: archiveURL)
        let staging: URL
        do {
            staging = try Placement.makeStaging(in: dest, for: archiveURL)
        } catch {
            phase = .problem(Self.problem(for: error, name: displayName, archive: self.archiveURL))
            return
        }
        let password = l.password
        let quarantine = archiveURL.path
        let sink = ProgressSink(onProgress: { [weak self] p in
            Task { @MainActor in
                guard let self, case .extracting = self.phase else { return }
                self.phase = .extracting(p)
            }
        }, onLowSpace: { [weak self] free in
            Task { @MainActor in
                // A cancel or a closed window that crossed the question has
                // already answered the engine; the extraction may be over.
                guard let self, self.sink?.isCancelled == false, case .extracting(let p) = self.phase else { return }
                self.phase = .lowSpace(free: free, progress: p)
            }
        })
        self.sink = sink
        activeStaging = staging
        phase = .extracting(0)
        Notifier.shared.extractionStarted()
        let handle = l.handle
        let name = l.title
        // Folder for several items is named after what is being extracted.
        let nameSource = levels.count > 1 ? URL(fileURLWithPath: name) : archiveURL
        thumbnails.hold()
        Task.detached(priority: .userInitiated) {
            let r = Result {
                try Self.produce(recipe, handle: handle, password: password, quarantineFrom: quarantine,
                                 renameCaseCollisions: renameCaseCollisions, skipDamaged: true, into: staging, sink: sink)
            }
            // Clean up here, off the main thread: when the app is quitting the
            // main queue may not run this task's continuation.
            if case .failure = r { Placement.discard(staging) }
            sink.markFinished()
            await MainActor.run {
                self.didExtract(r, staging: staging, dest: dest, nameSource: nameSource, name: name,
                                retry: .extract(recipe, renameCaseCollisions: renameCaseCollisions, dest: chosen),
                                wholeArchive: wholeArchive)
            }
        }
    }

    private func didExtract(_ r: Result<ExtractResult, Error>, staging: URL, dest: URL, nameSource: URL, name: String,
                            retry: Pending, wholeArchive: Bool) {
        Notifier.shared.extractionEnded()
        thumbnails.release()
        sink = nil
        switch r {
        case .success(let result):
            // What was left out is only in the archive.
            trashAfter = wholeArchive && result.isGood && Preferences.afterExtract == .trash
            damage = result.isGood ? nil : (result, name)
            // Extraction proves the password the data needed; a damaged file
            // may also be one it does not fit.
            if levels.count == 1, result.isGood { rememberIfAsked(current?.password) }
            do {
                let plan = try Placement.plan(staging: staging, archive: nameSource, dest: dest)
                if Placement.exists(plan.target) {
                    placement = plan
                    phase = .conflict(plan.target.lastPathComponent)
                } else {
                    activeStaging = nil
                    finish(try Placement.commit(plan, resolution: nil))
                }
            } catch {
                activeStaging = nil
                Placement.discard(staging)
                phase = .problem(Self.problem(for: error, name: displayName, archive: self.archiveURL))
            }
        case .failure(let e):
            activeStaging = nil
            guard let ee = e as? EngineError else {
                phase = .problem(Self.problem(for: e, name: displayName, archive: self.archiveURL))
                return
            }
            switch ee.kind {
            case .cancelled:
                phase = .browsing
            case .wrongPassword, .needPassword:
                askPassword(after: ee, for: retry)
            case .nameCollision:
                // Found before anything was written: ask, then retry renaming.
                pending = retry
                phase = .caseCollision(ee.detail ?? "")
            default:
                phase = .problem(Self.problem(for: ee, name: displayName, archive: self.archiveURL))
            }
        }
    }

    // MARK: - Testing

    /// 测试压缩包 applies to the archive shown. A disk image is left out: its
    /// files carry no checksums of their own to test them by, and so are
    /// files found in a damaged archive, already tested.
    var canTest: Bool {
        guard case .browsing = phase, let l = current else { return false }
        return l.disk == nil && !l.info.isDisc && !l.salvaged
    }

    /// Checks the archive shown, as it is saved.
    func test() {
        guard canTest, let l = current else { return }
        if needsPassword(nil) {
            pending = .test
            phase = .password(wrong: false)
            return
        }
        let sink = ProgressSink { [weak self] p in
            Task { @MainActor in
                guard let self, case .testing = self.phase else { return }
                self.phase = .testing(p)
            }
        }
        self.sink = sink
        phase = .testing(0)
        let (handle, password, name) = (l.handle, l.password, l.title)
        thumbnails.hold()
        Task.detached(priority: .userInitiated) {
            let r = Result { try Engine.test(handle, password: password, sink: sink) }
            sink.markFinished()
            await MainActor.run { self.didTest(r, name: name) }
        }
    }

    private func didTest(_ r: Result<TestResult, Error>, name: String) {
        thumbnails.release()
        sink = nil
        switch r {
        case .success(let result):
            // A damaged file may also be one the password does not fit.
            if levels.count == 1, result.isGood { rememberIfAsked(current?.password) }
            phase = .tested(result, name: name)
        case .failure(let e as EngineError) where e.kind == .cancelled:
            phase = .browsing
        case .failure(let e as EngineError) where e.kind == .wrongPassword || e.kind == .needPassword:
            askPassword(after: e, for: .test)
        case .failure(let e):
            phase = .problem(Self.problem(for: e, name: name, archive: self.archiveURL))
        }
    }

    /// The password did not open the data, or there was none: asks for it,
    /// then goes on with `retry`.
    private func askPassword(after error: EngineError, for retry: Pending) {
        var remembered = false
        var fromBook = false
        if var l = levels.popLast() {
            // One not typed now that does not fit is not the user's mistake.
            remembered = levels.isEmpty && l.password != nil && l.password == storedPassword
            fromBook = l.fromBook
            l.password = nil
            l.fromBook = false
            levels.append(l)
        }
        if remembered { forgetStored() }
        pending = retry
        phase = .password(wrong: error.kind == .wrongPassword && !remembered && !fromBook)
    }

    func resolveConflict(_ resolution: Placement.Resolution) {
        guard let plan = placement else { return }
        placement = nil
        activeStaging = nil
        do {
            finish(try Placement.commit(plan, resolution: resolution))
        } catch {
            Placement.discard(plan.staging)
            phase = .problem(Self.problem(for: error, name: displayName, archive: self.archiveURL))
        }
    }

    // MARK: Merging

    /// 合并 is offered: what is there and what was extracted are folders.
    var canMerge: Bool { placement.map(Merge.applies) ?? false }

    /// What was extracted waits to go here.
    var conflictTarget: URL? { placement?.target }

    private var merge: Merge?
    private var mergeCancelled: Flag?
    /// Set once files being moved into the folder are all there.
    private var mergeDone: Flag?

    /// Set on one thread, read on another.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var set = false
        var isSet: Bool {
            get { lock.withLock { set } }
            set { lock.withLock { set = newValue } }
        }
    }

    /// 合并: adds what is missing, after asking about files that differ.
    func mergeIntoExisting() {
        guard case .conflict = phase, let plan = placement else { return }
        let cancelled = Flag()
        mergeCancelled = cancelled
        phase = .merging
        Task.detached(priority: .userInitiated) {
            let r = Result { try Merge(plan) { cancelled.isSet } }
            await MainActor.run {
                // Called off: the window has gone on, or is closed.
                guard !cancelled.isSet else { return }
                self.mergeCancelled = nil
                switch r {
                case .success(let merge) where merge.clashes.isEmpty:
                    self.commit(merge, .skip)
                case .success(let merge):
                    self.merge = merge
                    self.phase = .mergeClash(merge.clashes)
                case .failure(let e):
                    self.mergeFailed(e)
                }
            }
        }
    }

    func resolveMerge(_ choice: Merge.Choice) {
        guard case .mergeClash = phase, let merge else { return }
        self.merge = nil
        commit(merge, choice)
    }

    private func commit(_ merge: Merge, _ choice: Merge.Choice) {
        guard let plan = placement else { return }
        // Half done it cannot be called off: the files are being moved.
        placement = nil
        activeStaging = nil
        // What is skipped is only in the archive.
        if choice == .skip, !merge.clashes.isEmpty { trashAfter = false }
        phase = .merging
        let done = Flag()
        mergeDone = done
        Task.detached(priority: .userInitiated) {
            let r = Result { try merge.commit(choice) }
            Placement.discard(plan.staging)
            done.isSet = true
            await MainActor.run {
                switch r {
                case .success: self.finish(plan.target)
                case .failure(let e): self.mergeFailed(e)
                }
            }
        }
    }

    private func mergeFailed(_ error: Error) {
        if let plan = placement { Placement.discard(plan.staging) }
        placement = nil
        activeStaging = nil
        phase = .problem(Self.problem(for: error, name: displayName, archive: archiveURL))
    }

    /// Merging can still be stopped.
    var canCancelMerge: Bool { mergeCancelled != nil }

    private func finish(_ result: URL) {
        if let damage {
            self.damage = nil
            // Told of once this is read: Finder would come up over it.
            if let onExtracted { onExtracted(result) } else { untold = result }
            phase = .extractedPartly(damage.result, name: damage.name)
            return
        }
        tell(result)
        if trashAfter {
            do {
                for part in SplitArchive.parts(of: archiveURL, count: Int(levels[0].info.volumes)) {
                    try FileManager.default.trashItem(at: part, resultingItemURL: nil)
                }
            } catch {
                phase = .problem(Problem(title: String(localized: "Can’t move \(Format.quoted(displayName)) to the Trash"),
                                         message: nil, detail: error.localizedDescription))
                return
            }
            // The archive is gone: nothing is left to browse.
            close()
            return
        }
        leave()
    }

    private func tell(_ result: URL) {
        if let onExtracted {
            onExtracted(result)
        } else {
            Notifier.shared.extracted([result], title: String(localized: "Extracted \(Format.quoted(displayName))",
                                                              comment: "Notification title when an extraction finished while the user was in another app"))
        }
    }

    /// What damage in the archive did to an extraction.
    static func damageText(_ r: ExtractResult) -> String {
        r.unsure ? String(localized: "Some of the extracted files may be damaged.")
            : String(localized: "\(r.damaged.count) damaged files were left out. The rest was extracted.")
    }

    /// An extraction is over: closes a window opened for it.
    private func leave() {
        if let p = pendingProblem {
            pendingProblem = nil
            phase = .problem(p)
        } else if closesAfterExtract {
            close()
        } else {
            selection = []
            phase = .browsing
        }
    }

    // MARK: - Password

    func submitPassword(_ pw: String) {
        // Return can reach both the field and the default button; act once.
        guard case .password = phase else { return }
        // Saved once it proves right: on opening, or when extraction succeeds.
        unsavedPassword = rememberPassword && levels.count <= 1 ? pw : nil
        switch pending {
        case .openThenExtractAll, .open:
            read(password: pw)
            return
        case .openNested(let url, let node, let from):
            // Only the opened file's password is remembered.
            unsavedPassword = nil
            pending = nil
            openNested(url, node: node, from: from, password: pw)
            return
        default: break
        }
        guard var l = levels.popLast() else { return }
        l.password = pw
        l.fromBook = false
        levels.append(l)
        let p = pending
        pending = nil
        switch p {
        case .extract(let recipe, let rename, let dest):
            extract(recipe, renameCaseCollisions: rename, dest: dest)
        case .install:
            phase = .browsing
            install()
        case .test:
            phase = .browsing
            test()
        case .save(let to):
            phase = .browsing
            save(to: to)
        case .saveAs(let plan):
            phase = .browsing
            saveAs(plan)
        case .openThenExtractAll, .open, .openNested, nil:
            phase = .browsing
        }
    }

    // MARK: - Cancel / close

    /// Esc and 取消: stop what is running, or step back, or close.
    /// The answer to a low-space question: go on writing.
    func continueDespiteLowSpace() {
        guard case .lowSpace(_, let p) = phase else { return }
        phase = .extracting(p)
        sink?.proceedDespiteLowSpace()
    }

    func cancel() {
        switch phase {
        case .extracting, .saving, .testing:
            sink?.cancel()
        case .salvaging:
            if levels.isEmpty { close() } else { sink?.cancel() }
        case .lowSpace(_, let p):
            phase = .extracting(p)
            sink?.cancel()
        case .password:
            if isPasswordForSave {
                afterSave = nil
                saveReturn = nil
                converting = nil
            }
            heading = nil
            pending = nil
            if levels.isEmpty { close() } else { phase = .browsing }
        case .merging where !canCancelMerge:
            break
        case .conflict, .merging, .mergeClash:
            mergeCancelled?.isSet = true
            mergeCancelled = nil
            merge = nil
            if let plan = placement { Placement.discard(plan.staging) }
            placement = nil
            activeStaging = nil
            phase = .browsing
        case .problem(let p):
            if levels.isEmpty || p.closesWindow { close() } else { phase = .browsing }
        case .caseCollision:
            pending = nil
            phase = .browsing
        case .license:
            // Not agreed to: it stays closed, and so does the window that has
            // nothing else to show.
            afterLicense = nil
            heading = nil
            pending = nil
            if levels.isEmpty { close() } else { phase = .browsing }
        case .installing(let p):
            // Copying stops by itself; before it, there is only the wait to
            // give up. Once copied, what is left is ejecting, a moment.
            if let sink {
                sink.cancel()
            } else if let appInstall {
                appInstall.cancel()
            } else if p < 1 {
                installAttempt += 1
                phase = .browsing
            }
        case .appRunning, .installDenied, .tested, .choosingFonts, .salvaged:
            phase = .browsing
        case .extractedPartly:
            if let untold { tell(untold) }
            untold = nil
            leave()
        case .installed, .installedFonts:
            finishInstalling()
        case .loading, .browsing, .ejectBusy:
            close()
        }
    }

    func close() {
        // Nothing half-done may stay next to the user's files: a waiting
        // placement is discarded; a running extraction cleans up when its
        // cancellation lands (see `didExtract`).
        if let plan = placement {
            Placement.discard(plan.staging)
            placement = nil
            activeStaging = nil
        }
        sink?.cancel()
        mergeCancelled?.isSet = true
        appInstall?.cancel()
        waiting?.cancel()
        thumbnails.stop()
        for copy in openedCopies { copy.cancel() }
        openedCopies = []
        onClose?()
    }

    /// True while the engine is still writing.
    var isBusy: Bool {
        if let mergeDone, !mergeDone.isSet { return true }
        return sink.map { !$0.isFinished } ?? appInstall.map { !$0.isFinished } ?? false
    }

    /// At quit: remove a staging folder whose result was never placed.
    func abandonStaging() {
        if let s = activeStaging { Placement.discard(s) }
        activeStaging = nil
    }

    // MARK: - Installing

    private var appInstall: AppInstall?
    /// Raised by each wait before copying: one given up installs nothing.
    private var installAttempt = 0
    /// The share of the progress that extracting what is installed took.
    private var installStart = 0.0
    /// Apps extracted to be installed, by what the list shows of them.
    private var extractedApps: [ExtractedApp: DiskApp] = [:]

    private struct ExtractedApp: Hashable {
        let level: String
        let revision: Int
        let path: String
    }

    /// The views that can be chosen: the layout only where there is one.
    var viewModes: [ViewMode] { ViewMode.allCases.filter { $0 != .layout || current?.disk?.layout != nil } }

    /// The view shown: a layout is of the top of its image alone; a folder
    /// in it, or a search, shows as icons.
    var shownMode: ViewMode {
        guard viewMode == .layout else { return viewMode }
        guard let l = current, l.disk?.layout != nil, l.folder.isEmpty, !isSearching else { return .icons }
        return .layout
    }

    /// The app 安装 installs: the one chosen, or the only one there is.
    var installable: DiskApp? {
        if let node = archivedApp { return extractedApps[extracted(node)] }
        guard let apps = current?.disk?.apps else { return nil }
        if selection.count == 1, let chosen = apps.first(where: { $0.url.lastPathComponent == selection.first }) { return chosen }
        return apps.count == 1 ? apps[0] : nil
    }

    /// The app in an archive that 安装 installs, once extracted: the one
    /// chosen, or, with nothing chosen, the one the archive is a package of.
    var archivedApp: Node? {
        guard let l = current, l.disk == nil else { return nil }
        guard !selection.isEmpty else { return l.tree.packagedApp }
        guard selection.count == 1, let node = l.tree.node(at: selection.first!), l.tree.isApp(node) else { return nil }
        return node
    }

    private func extracted(_ node: Node) -> ExtractedApp {
        ExtractedApp(level: current?.key ?? "", revision: revision, path: node.path)
    }

    /// The fonts 安装字体 installs: those chosen, or, with nothing chosen,
    /// all of a package of fonts.
    var installableFonts: [Node] {
        // On an image with apps, 安装 is for those.
        guard let l = current, l.disk?.apps.isEmpty ?? true else { return [] }
        guard !selection.isEmpty else { return l.tree.fontPackage }
        let chosen = selectedNodes
        return chosen.allSatisfy(\.isFont) ? chosen : []
    }

    /// The installer package to open, on an image that has no app.
    var installerPackage: URL? {
        guard let disk = current?.disk, disk.apps.isEmpty else { return nil }
        if selection.count == 1, let chosen = disk.packages.first(where: { $0.lastPathComponent == selection.first }) { return chosen }
        return disk.packages.count == 1 ? disk.packages[0] : nil
    }

    /// An app that could be installed had the image been mounted: 安装 says why not.
    var uninstallable: String? {
        guard let l = current, l.disk?.failure != nil else { return nil }
        let apps = l.tree.items(in: "").filter { $0.isDir && $0.ext == "app" }
        return apps.count == 1 ? apps[0].name : nil
    }

    /// The signatures read so far, by the app's place on its mounted image.
    @Published private(set) var signatures: [URL: CodeSignature] = [:]
    private var signaturesBeingRead: Set<URL> = []

    /// Reads `app`'s signature, once, to say what it says before installing.
    func readSignature(of app: DiskApp, then: ((CodeSignature) -> Void)? = nil) {
        if let known = signatures[app.url] {
            then?(known)
            return
        }
        guard signaturesBeingRead.insert(app.url).inserted || then != nil else { return }
        // Mounted until it is read, even if the window closes.
        let image = current?.disk?.image
        Task.detached(priority: .userInitiated) {
            let signature: CodeSignature
            do {
                signature = try CodeSignature.check(app.url)
            } catch {
                // Not even readable as an app: not one to install unasked.
                NSLog("Oru: the signature of %@ could not be read: %@", app.url.path, String(describing: error))
                signature = .invalid
            }
            await MainActor.run {
                _ = image
                self.signaturesBeingRead.remove(app.url)
                self.signatures[app.url] = signature
                then?(signature)
            }
        }
    }

    /// 安装, or 仍要安装 once the signature is known to be invalid.
    func install() {
        guard case .browsing = phase else { return }
        installStart = 0
        guard let app = installable else {
            if let node = archivedApp {
                extractToInstall([node]) { [weak self] urls in
                    guard let self else { return }
                    let app = DiskApp(urls[0])
                    self.extractedApps[self.extracted(node)] = app
                    self.install(app)
                }
                return
            }
            let fonts = installableFonts
            if !fonts.isEmpty {
                extractToInstall(fonts) { [weak self] in self?.chooseFonts($0) }
                return
            }
            guard let name = uninstallable, let failure = current?.disk?.failure else { return }
            phase = .problem(Problem(title: String(localized: "Can’t install \(Format.quoted(name))"),
                                     message: String(localized: "macOS can’t open this disk image."), detail: failure))
            return
        }
        install(app)
    }

    /// What is installed comes out of its archive first, into a folder of
    /// this window's.
    private func extractToInstall(_ nodes: [Node], then: @escaping ([URL]) -> Void) {
        guard let l = current else { return }
        if needsPassword(recipe(for: nodes, strip: Node.commonFolder(nodes), in: l).indices) {
            pending = .install
            phase = .password(wrong: false)
            return
        }
        // Reading it takes longer than copying it into place.
        let share = 0.6
        let sink = ProgressSink { [weak self] p in
            Task { @MainActor in
                guard let self, self.sink?.isCancelled == false, case .installing = self.phase else { return }
                self.phase = .installing(p * share)
            }
        }
        self.sink = sink
        phase = .installing(0)
        materialize(nodes, sink: sink) { [weak self] r in
            guard let self else { return }
            self.sink = nil
            switch r {
            case .success where sink.isCancelled:
                self.phase = .browsing
            case .success(let urls):
                // Extraction proves the password the data needed.
                if self.levels.count == 1 { self.rememberIfAsked(self.current?.password) }
                self.installStart = share
                then(urls)
            case .failure(let e as EngineError) where e.kind == .cancelled:
                self.phase = .browsing
            case .failure(let e as EngineError) where e.kind == .wrongPassword || e.kind == .needPassword:
                self.askPassword(after: e, for: .install)
            case .failure(let e):
                let name = nodes.count == 1 ? nodes[0].name : self.displayName
                self.phase = .problem(Self.problem(for: e, name: name, archive: self.archiveURL))
            }
        }
    }

    /// Installs `files`, asking first which version when they hold the
    /// same fonts in several.
    private func chooseFonts(_ files: [URL]) {
        phase = .installing(1)
        Task.detached(priority: .userInitiated) {
            let r = Result { try FontInstall.versions(of: files) }
            await MainActor.run {
                switch r {
                case .success(let versions):
                    if versions.isEmpty { self.installFonts(files) } else { self.phase = .choosingFonts(versions, chosen: FontInstall.suggested(versions)) }
                case .failure(let e):
                    self.fontsFailed(e)
                }
            }
        }
    }

    /// A version clicked takes the place of those it repeats; one that
    /// repeats none can be left out.
    func chooseFontVersion(_ i: Int) {
        guard case .choosingFonts(let versions, var chosen) = phase else { return }
        let repeated = versions.indices.filter { $0 != i && versions[$0].repeats(versions[i]) }
        if !chosen.contains(i) {
            chosen.subtract(repeated)
            chosen.insert(i)
        } else if repeated.isEmpty {
            chosen.remove(i)
        }
        phase = .choosingFonts(versions, chosen: chosen)
    }

    func installChosenFonts() {
        guard case .choosingFonts(let versions, let chosen) = phase, !chosen.isEmpty else { return }
        installFonts(chosen.sorted().flatMap { versions[$0].files })
    }

    private func installFonts(_ files: [URL]) {
        // A moment, and not called off halfway.
        phase = .installing(1)
        Task.detached(priority: .userInitiated) {
            let r = Result { try FontInstall.run(files) }
            await MainActor.run {
                switch r {
                case .success(let n): self.phase = .installedFonts(n)
                case .failure(let e): self.fontsFailed(e)
                }
            }
        }
    }

    private func fontsFailed(_ error: Error) {
        if let e = error as? FontInstall.Unusable {
            phase = .problem(Problem(title: String(localized: "Can’t install \(Format.quoted(e.name))"),
                                     message: String(localized: "macOS can’t read a font from this file."), detail: nil))
        } else {
            phase = .problem(Problem(title: String(localized: "Can’t install the fonts"), message: nil, detail: String(describing: error)))
        }
    }

    /// The fonts to install come from several folders or in several
    /// formats: which version to install is asked for.
    var mayChooseFonts: Bool { Set(installableFonts.map { [$0.parent, $0.ext] }).count > 1 }

    private func install(_ app: DiskApp) {
        guard signatures[app.url] == nil else { return installChecked(app) }
        phase = .installing(installStart)
        installAttempt += 1
        let attempt = installAttempt
        readSignature(of: app) { [weak self] signature in
            guard let self, self.installAttempt == attempt, case .installing = self.phase else { return }
            self.phase = .browsing
            // The warning is up now, with 仍要安装.
            if signature != .invalid { self.installChecked(app) }
        }
    }

    private func installChecked(_ app: DiskApp) {
        if app.running != nil { phase = .appRunning(app) } else { copy(app) }
    }

    /// 退出并安装: asks the running copy to quit, which may ask its user to
    /// save first; still running after a while, the question comes back.
    func quitAndInstall() {
        guard case .appRunning(let app) = phase else { return }
        if app.running == .current {
            // Put in place while this one runs, which keeps what it has
            // loaded, so a failure can still be told here.
            AppDelegate.shared.settleForQuit { [weak self] in self?.copy(app) }
            return
        }
        app.running?.terminate()
        phase = .installing(installStart)
        installAttempt += 1
        let attempt = installAttempt
        Task {
            for _ in 0..<120 where app.running != nil {
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard installAttempt == attempt, case .installing = phase else { return }
            phase = .browsing
            installChecked(app)
        }
    }

    private func copy(_ app: DiskApp) {
        let failed = { [weak self] (error: Error) in
            self?.phase = .problem(Problem(title: String(localized: "Can’t install \(Format.quoted(app.name))"),
                                           message: nil, detail: String(describing: error)))
        }
        let job = AppInstall(app) { [weak self] p in
            Task { @MainActor in
                guard let self, case .installing = self.phase else { return }
                self.phase = .installing(self.installStart + p * (1 - self.installStart))
            }
        }
        appInstall = job
        phase = .installing(installStart)
        let image = current?.disk?.image
        let updatesSelf = app.running == .current
        Task.detached(priority: .userInitiated) {
            let r: Result<(needed: UInt64, free: UInt64)?, Error> = Result {
                let short = try Self.shortfall([Need(folder: DiskApp.folder, bytes: try job.size())])
                if short == nil { try job.run() }
                return short
            }
            await MainActor.run {
                _ = image
                self.appInstall = nil
                switch r {
                case .success(let short?):
                    self.phase = .problem(Problem(title: String(localized: "Can’t install \(Format.quoted(app.name))"),
                                                  message: Self.lowSpace(short), detail: nil))
                case .success(nil) where updatesSelf:
                    // Quitting ejects the image.
                    AppDelegate.shared.restart(as: app.target)
                case .success(nil):
                    self.ejectAfterInstalling(DiskApp(app.target))
                case .failure(is CancellationError):
                    self.phase = .browsing
                case .failure(let e) where Self.isDenied(e):
                    NSLog("Oru: %@ could not be replaced: %@", app.target.path, String(describing: e))
                    self.phase = .installDenied(app)
                case .failure(let e):
                    failed(e)
                }
            }
        }
    }

    /// App 管理 stops the change with EPERM; missing file permissions are EACCES.
    nonisolated private static func isDenied(_ error: Error) -> Bool {
        var e: NSError? = error as NSError
        while let now = e {
            if now.domain == NSPOSIXErrorDomain { return now.code == EPERM }
            e = now.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    /// Installed, the image has done its work: it is ejected, unless it
    /// was open in Finder before.
    private func ejectAfterInstalling(_ app: DiskApp) {
        guard let l = current, let image = l.disk?.image, !image.borrowed else {
            phase = .installed(app, ejected: false)
            return
        }
        phase = .installing(1)
        thumbnails.stop()
        preview.stop()
        Task.detached(priority: .userInitiated) {
            let r = Result {
                try Engine.release(l.handle)
                try image.eject()
            }
            await MainActor.run {
                switch r {
                case .success:
                    self.phase = .installed(app, ejected: true)
                case .failure(let e):
                    NSLog("Oru: could not eject %@: %@", image.volume.path, String(describing: e))
                    self.phase = .ejectBusy(app, by: (e as? ImageBusy)?.holder)
                }
            }
        }
    }

    /// 挂载 applies to the opened file, not to an image inside it, whose
    /// copy goes with the window.
    var canMount: Bool { isBrowsingNow && levels.count == 1 && DiskImage.isMountable(archiveURL) }

    /// 挂载: puts the disk in Finder, as the system does by itself, and is
    /// done with the window.
    func mount() {
        guard canMount, let l = current else { return }
        if let image = l.disk?.image, image.borrowed {
            // It is there already.
            launch(image.volume)
            return
        }
        thumbnails.stop()
        preview.stop()
        phase = .loading
        let url = archiveURL
        Task.detached(priority: .userInitiated) {
            let r = Result {
                // Attached out of sight for this window, it would stay so.
                if let image = l.disk?.image {
                    try Engine.release(l.handle)
                    try image.eject()
                }
            }
            await MainActor.run {
                switch r {
                case .success:
                    self.launch(url, with: DiskImage.mounter)
                    self.close()
                case .failure(let e):
                    // What reads the image was given up for this.
                    self.levels = []
                    let holder = (e as? ImageBusy)?.holder
                    self.phase = .problem(Problem(
                        title: String(localized: "Can’t mount \(Format.quoted(self.displayName))"),
                        message: holder.map { String(localized: "\(Format.quoted($0)) is using a file on it. Quit it, then try again.") },
                        detail: String(describing: e)))
                }
            }
        }
    }

    /// 重试 on an image that was in use.
    func retryEject() {
        guard case .ejectBusy(let app, _) = phase else { return }
        ejectAfterInstalling(app)
    }

    /// 打开 the app just installed; the window is done then.
    func openInstalled() {
        guard case .installed(let app, _) = phase else { return }
        launch(app.url)
        finishInstalling()
    }

    /// A disk image has done its work, and so has the mini window; the
    /// workspace stays open on an archive.
    private func finishInstalling() {
        if closesAfterExtract || current?.disk != nil { close() } else { phase = .browsing }
    }

    /// 打开字体册, where the fonts installed are.
    func openFontBook() {
        guard case .installedFonts = phase else { return }
        guard let fontBook = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.FontBook") else {
            preconditionFailure("macOS without its Font Book")
        }
        launch(fontBook)
        finishInstalling()
    }

    func showInstalled() {
        guard case .installed(let app, _) = phase else { return }
        #if DEBUG
        if ProcessInfo.processInfo.environment["PZ_NO_LAUNCH"] != nil { return finishInstalling() }
        #endif
        NSWorkspace.shared.activateFileViewerSelecting([app.url])
        finishInstalling()
    }

    /// 用“安装器”打开. The image stays mounted while Installer reads it.
    func openInstallerPackage() {
        guard case .browsing = phase, let package = installerPackage else { return }
        // By name: the user may have another app open packages.
        guard let installer = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.installer") else {
            preconditionFailure("macOS without its Installer")
        }
        launch(package, with: installer)
    }

    /// 打开系统设置, at App 管理.
    func openAppManagement() {
        guard case .installDenied = phase else { return }
        phase = .browsing
        launch(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles")!)
    }

    private func launch(_ url: URL, with app: URL? = nil) {
        #if DEBUG
        // The snapshot harness puts no other app on the screen.
        if ProcessInfo.processInfo.environment["PZ_NO_LAUNCH"] != nil {
            NSLog("Snapshot: opened %@", url.path)
            return
        }
        #endif
        if let app {
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Temporary copies (open, Quick Look, drag out)

    /// Temporary folders used only while this window is open (Quick Look,
    /// nested archives, drag-out), removed when it closes, whichever way it
    /// closes (see MiniWindowController.windowWillClose).
    nonisolated let windowTemps = TempScope()

    /// Thumbnails for the icon views; they give way to every other use of
    /// the engine on this archive (see `Thumbnails.hold`).
    lazy var thumbnails = Thumbnails(session: self)

    /// The selected file's preview, shown by the inspector and the gallery
    /// alike, so the file is extracted once for both.
    let preview = InspectorPreview()

    /// Which archive the list shows, opened or nested: what a thumbnail is
    /// kept under. Nil before the archive is read.
    var levelKey: String? {
        levels.isEmpty ? nil : levels.map(\.pathInParent).joined(separator: "\u{1}")
    }

    /// Extract `nodes` to a fresh temporary folder; returns their URLs.
    /// `outlivesWindow`: the copy is handed to another app (open with its
    /// default app), which may still use it after this window closes, so
    /// it is left for the next launch's cleanup of copies over a day old.
    /// Returns the temporary folder, for a caller that removes its copy
    /// early; `sink` lets it cancel the extraction.
    @discardableResult
    func materialize(_ nodes: [Node], from level: Level? = nil, outlivesWindow: Bool = false, renameCaseCollisions: Bool = false,
                     sink: ProgressSink = ProgressSink { _ in },
                     completion: @escaping (Result<[URL], Error>) -> Void) -> URL? {
        guard let l = level ?? current else { return nil }
        let dir = outlivesWindow ? TempFiles.newFolder() : windowTemps.newFolder()
        // Search results may come from several folders.
        let strip = Node.commonFolder(nodes)
        let recipe = recipe(for: nodes, strip: strip, in: l)
        let (handle, password, quarantine) = (l.handle, l.password, archiveURL.path)
        thumbnails.hold()
        Task.detached(priority: .userInitiated) {
            let r = Result {
                try Self.produce(recipe, handle: handle, password: password, quarantineFrom: quarantine,
                                 renameCaseCollisions: renameCaseCollisions, into: dir, sink: sink)
            }
                .map { nodes.map { dir.appendingPathComponent($0.path(below: strip)) } }
            sink.markFinished()
            // A failed copy that outlives the window would wait for the next
            // launch to be removed, and it may be large (stopped at the
            // space floor). The window's own are removed with the window.
            if outlivesWindow, case .failure = r {
                do {
                    try FileManager.default.removeItem(at: dir)
                } catch {
                    NSLog("Oru: could not remove temporary folder %@: %@", dir.path, error.localizedDescription)
                }
            }
            await MainActor.run {
                self.thumbnails.release()
                completion(r)
            }
        }
        return dir
    }

    /// Synchronous variant for drag-and-drop providers (called off the main thread).
    nonisolated static func materializeBlocking(handle: ArchiveHandle, recipe: Recipe,
                                                password: String?, quarantineFrom: String, name: String,
                                                in dir: URL) throws -> URL {
        try produce(recipe, handle: handle, password: password, quarantineFrom: quarantineFrom,
                    renameCaseCollisions: false, into: dir, sink: ProgressSink { _ in })
        return dir.appendingPathComponent(name)
    }

    private func openWithDefaultApp(_ node: Node) {
        guard let l = current else { return }
        // An encrypted file opens only after the password is known; once it
        // is entered the window returns to the list (nothing is extracted).
        if needsPassword(recipe(for: [node], strip: node.parent, in: l).indices) {
            pending = nil
            phase = .password(wrong: false)
            return
        }
        materialize([node], outlivesWindow: true) { [weak self] r in
            guard let self else {
                // The window is closed: what was asked for opens all the same.
                if case .success(let urls) = r { NSWorkspace.shared.open(urls[0]) }
                return
            }
            do {
                let copy = try r.get()[0]
                if node.isWebPage, try WebPage.needsOthers(copy, node: node, in: l.tree) {
                    self.openAmongOthers(node, in: l)
                } else {
                    self.openCopy(copy, of: node)
                }
            } catch {
                self.phase = .problem(Self.problem(for: error, name: node.name, archive: self.archiveURL))
            }
        }
    }

    /// Opens a web page from a copy of the whole archive, where every
    /// file it uses has its place.
    private func openAmongOthers(_ node: Node, in l: Level) {
        let all = l.tree.items(in: "")
        if needsPassword(recipe(for: all, strip: "", in: l).indices) {
            pending = nil
            phase = .password(wrong: false)
            return
        }
        let sink = ProgressSink { [weak self] p in
            Task { @MainActor in
                guard let self, case .extracting = self.phase else { return }
                self.phase = .extracting(p)
            }
        }
        self.sink = sink
        phase = .extracting(0)
        materialize(all, from: l, outlivesWindow: true, renameCaseCollisions: true, sink: sink) { [weak self] r in
            guard let self else { return }
            self.sink = nil
            self.phase = .browsing
            switch r {
            case .success(let urls):
                self.openCopy(urls[0].deletingLastPathComponent().appendingPathComponent(node.path), of: node)
            case .failure(let e as EngineError) where e.kind == .cancelled:
                break
            case .failure(let e):
                self.phase = .problem(Self.problem(for: e, name: node.name, archive: self.archiveURL))
            }
        }
    }

    private func openCopy(_ copy: URL, of node: Node) {
        watch(copy, as: node.path)
        #if DEBUG
        // The snapshot harness edits the copy itself, no app on screen.
        if ProcessInfo.processInfo.environment["PZ_NO_LAUNCH"] != nil {
            NSLog("Snapshot: opened copy %@", copy.path)
            return
        }
        #endif
        NSWorkspace.shared.open(copy)
    }

    func show(_ problem: Problem) {
        phase = .problem(problem)
    }

    // MARK: - Producing files

    /// How nodes of the list become files on disk. Unedited, the engine
    /// writes them itself, stripping `strip`. Edited, what the list shows
    /// may be renamed or added, so the entries are extracted as stored and
    /// `steps` lay everything out as shown, added files copied in.
    struct Recipe: Sendable {
        /// The entries the engine extracts; nil for all.
        let indices: [UInt32]?
        let strip: String
        let steps: [Step]?

        enum Step: Sendable {
            case folder(String)
            /// An entry extracted at its stored path, moved to `to`.
            case entry(stored: String, to: String)
            /// An added file or link, copied from disk.
            case copy(URL, to: String)
        }
    }

    /// The archive shown has edits not yet saved.
    var isEditedHere: Bool { current.map { drafts[$0.key] != nil } ?? false }

    /// Something not yet saved: the items, or the password.
    var isEdited: Bool { !drafts.isEmpty || protection != nil }

    /// A new password for the whole archive (or none), set with 设置密码
    /// and written by 存储. Kept apart from the level's password, which
    /// reads the archive as it is on disk until the save succeeds.
    @Published private(set) var protection: UpdateRequest.Protection? {
        didSet { AppState.shared.refresh() }
    }

    /// Sets the password the archive will have once saved, undoably;
    /// nil keeps the one it has.
    func setProtection(_ p: UpdateRequest.Protection?) {
        precondition(isBrowsingNow && levels.count == 1, "a password set away from the opened file")
        let old = protection
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { s in
            s.stepOut(to: "")
            s.setProtection(old)
        }
        undoManager.setActionName(String(localized: "Set Password"))
        undoManager.endUndoGrouping()
        protection = p
    }

    /// 去掉密码: every file written unencrypted, or, when nothing on disk is
    /// encrypted (a new password set and not yet saved), no change.
    func removePassword() {
        guard let l = levels.first else { return }
        setProtection(l.info.needsPassword ? UpdateRequest.Protection(password: nil, encryption: nil, encryptNames: false) : nil)
    }

    /// Asks the window for 设置密码 (the inspector's 设置… / 更改…).
    var onPasswordRequest: (() -> Void)?

    enum Encryption { case unencrypted, all, partial }

    /// How much of the archive shown is encrypted: as it will be saved,
    /// with a new password set, else as it is. Files without data carry no
    /// encryption in either format and are not counted.
    var encryption: Encryption? {
        guard let l = current else { return nil }
        if levels.count == 1, let p = protection { return p.password == nil ? .unencrypted : .all }
        let files = l.info.entries.filter { !$0.isDir && $0.size != 0 }
        let encrypted = files.filter(\.encrypted).count
        return encrypted == 0 ? .unencrypted : encrypted == files.count ? .all : .partial
    }

    func recipe(for nodes: [Node], strip: String, in level: Level) -> Recipe {
        guard drafts[level.key] != nil else {
            return Recipe(indices: level.tree.indices(for: nodes), strip: strip, steps: nil)
        }
        var steps: [Recipe.Step] = []
        var indices: [UInt32] = []
        func add(_ n: Node) {
            let to = n.path(below: strip)
            if n.isDir {
                steps.append(.folder(to))
            } else if let i = n.entryIndex, let stored = n.storedPath {
                indices.append(i)
                steps.append(.entry(stored: stored, to: to))
            } else if let source = n.source {
                steps.append(.copy(source, to: to))
            } else {
                preconditionFailure("\(n.path) is neither an entry nor an added file")
            }
        }
        for n in nodes {
            add(n)
            if n.isDir { level.tree.descendants(of: n.path).forEach(add) }
        }
        return Recipe(indices: indices.sorted(), strip: strip, steps: steps)
    }

    /// Writes what `recipe` describes into `dir`, an existing empty folder.
    /// Damaged files are left out only with `skipDamaged`.
    @discardableResult
    nonisolated static func produce(_ recipe: Recipe, handle: ArchiveHandle, password: String?, quarantineFrom: String?,
                                    renameCaseCollisions: Bool, skipDamaged: Bool = false, into dir: URL, sink: ProgressSink) throws -> ExtractResult {
        guard let steps = recipe.steps else {
            let req = ExtractRequest(indices: recipe.indices, dest: dir.path, stripPrefix: recipe.strip,
                                     password: password, quarantineFrom: quarantineFrom,
                                     renameCaseCollisions: renameCaseCollisions, skipDamaged: skipDamaged)
            return try Engine.extract(handle, req, sink: sink)
        }
        let fm = FileManager.default
        // On the destination's volume, so the moves below are renames.
        let scratch = dir.appendingPathComponent(".oru-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer {
            do {
                try fm.removeItem(at: scratch)
            } catch {
                NSLog("Oru: could not remove %@: %@", scratch.path, error.localizedDescription)
            }
        }
        var result = ExtractResult(damaged: [], unsure: false)
        if let indices = recipe.indices, !indices.isEmpty {
            let req = ExtractRequest(indices: indices, dest: scratch.path, stripPrefix: "",
                                     password: password, quarantineFrom: quarantineFrom,
                                     renameCaseCollisions: renameCaseCollisions, skipDamaged: skipDamaged)
            result = try Engine.extract(handle, req, sink: sink)
        }
        for step in steps {
            switch step {
            case .folder(let to):
                try fm.createDirectory(at: dir.appendingPathComponent(to), withIntermediateDirectories: true)
            case .entry(let stored, _) where result.damaged.contains(stored):
                break
            case .entry(let stored, let to):
                let target = dir.appendingPathComponent(to)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: scratch.appendingPathComponent(stored), to: target)
            case .copy(let source, let to):
                let target = dir.appendingPathComponent(to)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: source, to: target)
            }
        }
        return result
    }

    // MARK: - Editing

    /// The archive shown can be edited: the engine can write its format
    /// (ZIP, 7z not split in parts) and that of every archive it is inside,
    /// each read from an entry of the one above, since saving writes them
    /// all, innermost first.
    var canEdit: Bool {
        guard isBrowsingNow, !levels.isEmpty else { return false }
        for (i, l) in levels.enumerated() {
            guard l.info.editable else { return false }
            // Saving writes the names as read now: a reading not yet confirmed
            // would become the names for good.
            if l.info.encoding?.unsure == true { return false }
            if i > 0 && l.origin == nil { return false }
        }
        return true
    }

    /// 存储, 存储为… and 复原 apply: edits not yet saved, from wherever
    /// the window is, a nested archive that cannot be edited included.
    var canSave: Bool { isEdited && isBrowsingNow }

    /// 撤销 and 重做 apply. A step may belong to another archive than the
    /// one shown: undoing it goes there.
    var canUndo: Bool { isBrowsingNow }

    /// 设置密码… applies: to the opened file only.
    var canSetPassword: Bool { canEdit && levels.count == 1 }

    private var editItems: [TreeItem] {
        guard let l = current else { preconditionFailure("editing with no archive read") }
        return items(of: l)
    }

    /// What `level` holds as edited, or as saved.
    private func items(of level: Level) -> [TreeItem] {
        drafts[level.key] ?? level.info.entries.map(TreeItem.init)
    }

    /// Makes `items` what the archive shown holds, undoably under `name`.
    /// `moves`: items it moved or renamed, whose nested archives' edits go
    /// with them.
    private func change(to items: [TreeItem]?, name: String, moves: [(String, String)] = []) {
        guard let l = current else { preconditionFailure("editing with no archive read") }
        var state = drafts
        state[l.key] = items
        reconcile(&state, below: l.key, before: self.items(of: l), after: items ?? l.info.entries.map(TreeItem.init),
                  moves: moves)
        apply(state, at: l.key, folder: l.folder, name: name)
    }

    /// The edits of archives inside the one at `key`, now holding `items`,
    /// follow those archives where they moved, and go with any deleted or
    /// replaced (an undo brings them back). Copies (复制) are as saved.
    private func reconcile(_ state: inout [String: [TreeItem]], below key: String, before: [TreeItem], after: [TreeItem],
                           moves: [(String, String)]) {
        let prefix = key.isEmpty ? "" : key + "\u{1}"
        let moved = { (p: String) -> String in
            for (old, new) in moves {
                if p == old { return new }
                if p.hasPrefix(old + "/") { return new + p.dropFirst(old.count) }
            }
            return p
        }
        // The nested archive a key below `key` is in, at this level; nil for others.
        let child = { (k: String) -> String? in
            guard k != key, k.hasPrefix(prefix) else { return nil }
            return String(k.dropFirst(prefix.count).split(separator: "\u{1}", maxSplits: 1, omittingEmptySubsequences: false)[0])
        }
        var renamed: [String: String] = [:]
        for k in state.keys {
            guard let path = child(k), renamed[path] == nil else { continue }
            let to = moved(path)
            let entry = { (items: [TreeItem], p: String) in
                items.first { $0.path == p && !$0.isDir && $0.source == nil }?.entryIndex
            }
            guard let origin = entry(before, path), entry(after, to) == origin else {
                renamed[path] = ""
                continue
            }
            renamed[path] = to
        }
        let rekey = { (k: String, path: String, to: String) -> String in
            prefix + to + k.dropFirst(prefix.count + path.count)
        }
        var out: [String: [TreeItem]] = [:]
        for (k, v) in state {
            guard let path = child(k), let to = renamed[path] else {
                out[k] = v
                continue
            }
            if !to.isEmpty { out[rekey(k, path, to)] = v }
        }
        state = out
        for (path, to) in renamed where !to.isEmpty && to != path {
            for copy in openedCopies where child(copy.level) == path {
                copy.level = rekey(copy.level, path, to)
            }
        }
    }

    /// Undo and redo: out of nested archives to the one the step changed,
    /// before anything changes under them; into it after.
    private func step(_ state: [String: [TreeItem]], at key: String, folder: String, name: String) {
        stepOut(to: key)
        apply(state, at: key, folder: folder, name: name)
        guard current?.key != key else { return }
        remember()
        let nested = key.isEmpty ? [] : key.components(separatedBy: "\u{1}")
        travel(to: Location(nested: nested, folder: folder))
    }

    /// Leaves the nested archives inside the one at `key`, if it is shown.
    private func stepOut(to key: String) {
        guard let i = levels.firstIndex(where: { $0.key == key }), i < levels.count - 1 else { return }
        remember()
        levels.removeLast(levels.count - 1 - i)
        searchText = ""
        selection = []
    }

    /// Puts `state` in place of every draft, as one step undone under
    /// `name`; `key` is the archive the step changed, `folder` where.
    private func apply(_ state: [String: [TreeItem]], at key: String, folder: String, name: String) {
        let old = drafts
        undoManager.beginUndoGrouping()
        undoManager.registerUndo(withTarget: self) { s in
            // The window offers this undo manager only while the list is shown.
            precondition(s.canUndo, "an edit was undone while the window is busy")
            s.step(old, at: key, folder: folder, name: name)
        }
        undoManager.setActionName(name)
        undoManager.endUndoGrouping()
        drafts = state
        showDrafts(changed: Set(old.keys).union(state.keys).filter { old[$0] != state[$0] })
    }

    /// Rebuilds the lists of the archives at `changed` keys that are open,
    /// keeping what still exists chosen.
    private func showDrafts(changed: Set<String>) {
        for i in levels.indices where changed.contains(levels[i].key) {
            var l = levels[i]
            l.tree = Tree(items: items(of: l))
            // A folder undone away: show the nearest one left.
            while !l.folder.isEmpty && l.tree.node(at: l.folder) == nil {
                l.folder = (l.folder as NSString).deletingLastPathComponent
            }
            levels[i] = l
        }
        guard let l = current else { return }
        let gone = selection.filter { l.tree.node(at: $0) == nil }
        if !gone.isEmpty { selection.subtract(gone) }
        if let c = cursor, l.tree.node(at: c) == nil { cursor = nil }
        pruneHistory()
        revision += 1
    }

    /// Places in 返回 and 前进 an edit took away are dropped: a folder gone,
    /// or an archive inside gone or replaced (what it held may differ).
    private func pruneHistory() {
        guard !levels.isEmpty else { return }
        enum Found { case nothing, unknown, item(isDir: Bool, pending: Bool) }
        // What the archive at `key` holds at `path`; unknown for one never entered.
        let find = { (path: String, key: String) -> Found in
            if let l = self.levels.first(where: { $0.key == key }) {
                guard let n = l.tree.node(at: path) else { return .nothing }
                return .item(isDir: n.isDir, pending: n.pending)
            }
            guard let l = self.level(at: key) else { return .unknown }
            let items = self.items(of: l)
            if let i = items.first(where: { $0.path == path }) { return .item(isDir: i.isDir, pending: i.pending) }
            // A folder with no item of its own.
            return items.contains { $0.path.hasPrefix(path + "/") } ? .item(isDir: true, pending: false) : .nothing
        }
        let valid = { (loc: Location) -> Bool in
            var key = ""
            for path in loc.nested {
                switch find(path, key) {
                case .nothing: return false
                case .unknown: return true
                case .item(let isDir, let pending): if isDir || pending { return false }
                }
                key = Self.key(path, in: key)
            }
            guard !loc.folder.isEmpty else { return true }
            switch find(loc.folder, key) {
            case .nothing: return false
            case .unknown: return true
            case .item(let isDir, _): return isDir
            }
        }
        let back = backStack.filter(valid)
        if back.count != backStack.count { backStack = back }
        let forward = forwardStack.filter(valid)
        if forward.count != forwardStack.count { forwardStack = forward }
    }

    /// Names of `folder`'s items, folders with no item of their own
    /// included, as stored.
    private func names(in folder: String, items: [TreeItem]) -> Set<String> {
        let prefix = folder.isEmpty ? "" : folder + "/"
        var out = Set<String>()
        for i in items where i.path.hasPrefix(prefix) {
            let rest = i.path.dropFirst(prefix.count)
            out.insert(String(rest.split(separator: "/", maxSplits: 1)[0]))
        }
        return out
    }

    /// The same, lower-cased: APFS and Windows ignore case.
    private func takenNames(in folder: String, items: [TreeItem]) -> Set<String> {
        Set(names(in: folder, items: items).map { $0.lowercased() })
    }

    /// `name`, or Finder's "name 2.ext", "name 3.ext"… if taken in `folder`.
    private func freeName(_ name: String, isDir: Bool, in folder: String, items: [TreeItem]) -> String {
        let taken = takenNames(in: folder, items: items)
        guard taken.contains(name.lowercased()) else { return name }
        let ext = isDir ? "" : (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"
            if !taken.contains(candidate.lowercased()) { return candidate }
            n += 1
        }
    }

    private static func joined(_ folder: String, _ name: String) -> String {
        folder.isEmpty ? name : folder + "/" + name
    }

    /// Finder and AppleDouble files: never added, as compressing leaves them
    /// out (the engine's compress::is_junk).
    private static func isJunk(_ name: String) -> Bool {
        name == ".DS_Store" || name.hasPrefix("._") || name == "__MACOSX"
            || name == ".Spotlight-V100" || name == ".Trashes" || name == ".fseventsd"
    }

    /// What to do with an item whose name is taken where it goes. 合并 is
    /// offered only when both are folders.
    enum Clash { case replace, keepBoth, merge }

    /// A name taken where an item goes; `folders` when both are folders,
    /// which can be merged.
    struct Clashing {
        let name: String
        let folders: Bool
    }

    /// Whether the item named `name` in `folder` is a folder (one with no
    /// entry of its own included); nil when there is none.
    private func isFolder(_ name: String, in folder: String, items: [TreeItem]) -> Bool? {
        let path = Self.joined(folder, name).lowercased()
        var found: Bool?
        for i in items {
            let p = i.path.lowercased()
            if p == path { return i.isDir }
            if p.hasPrefix(path + "/") { found = true }
        }
        return found
    }

    /// The names among `urls` already used in `folder` (ignoring case).
    func clashes(_ urls: [URL], in folder: String) -> [Clashing] {
        let items = editItems
        let taken = takenNames(in: folder, items: items)
        return urls.compactMap { url in
            let name = Self.windowsSafe(url.lastPathComponent)
            guard !Self.isJunk(name), taken.contains(name.lowercased()) else { return nil }
            let dir = (try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])).map { $0.isDirectory == true && $0.isSymbolicLink != true }
            return Clashing(name: name, folders: dir == true && isFolder(name, in: folder, items: items) == true)
        }
    }

    /// Puts `incoming` (final paths) into `items`, as Finder's 合并 does: a
    /// folder meeting a folder of the same name becomes one with it (its
    /// contents go on under the folder already there, whose name they take);
    /// anything else of the same name gives way to what comes in.
    private static func merge(_ incoming: [TreeItem], into items: inout [TreeItem], replaced: inout [String]) {
        // Every path there now, folders implied by their contents included.
        var present: [String: (path: String, isDir: Bool)] = [:]
        for i in items {
            present[i.path.lowercased()] = (i.path, i.isDir)
            var up = (i.path as NSString).deletingLastPathComponent
            while !up.isEmpty, present[up.lowercased()] == nil {
                present[up.lowercased()] = (up, true)
                up = (up as NSString).deletingLastPathComponent
            }
        }
        var gone = Set<String>()
        var renames: [(String, String)] = []
        var added: [TreeItem] = []
        // Folders before what they hold.
        for var item in incoming.sorted(by: { $0.path.split(separator: "/").count < $1.path.split(separator: "/").count }) {
            for (from, to) in renames where item.path.lowercased().hasPrefix(from.lowercased() + "/") {
                item.path = to + item.path.dropFirst(from.count)
                break
            }
            let key = item.path.lowercased()
            if let there = present[key] {
                if there.isDir && item.isDir {
                    if there.path != item.path { renames.insert((item.path, there.path), at: 0) }
                    continue
                }
                gone.insert(key)
                replaced.append(there.path)
                for k in present.keys where k.hasPrefix(key + "/") { present[k] = nil }
            }
            present[key] = (item.path, item.isDir)
            added.append(item)
        }
        if !gone.isEmpty {
            items.removeAll { i in
                var p = i.path.lowercased()
                while !p.isEmpty {
                    if gone.contains(p) { return true }
                    p = (p as NSString).deletingLastPathComponent
                }
                return false
            }
        }
        items += added
    }

    /// The name an added file is stored under, as compressing stores it
    /// (the engine's compress::windows_safe): characters Windows cannot use
    /// become full-width look-alikes, and so do a trailing dot or space.
    /// Shown so from the start, what is listed is what is saved.
    nonisolated static func windowsSafe(_ name: String) -> String {
        var s = String(name.precomposedStringWithCanonicalMapping.map { (c: Character) -> Character in
            switch c {
            case ":": "："
            case "*": "＊"
            case "?": "？"
            case "\"": "＂"
            case "<": "＜"
            case ">": "＞"
            case "|": "｜"
            case "\\": "＼"
            default: c.unicodeScalars.count == 1 && c.unicodeScalars.first!.value < 0x20 ? "_" : c
            }
        })
        if s.hasSuffix(".") {
            s.removeLast()
            s.append("．")
        } else if s.hasSuffix(" ") {
            s.removeLast()
            s.append("\u{a0}")
        }
        return s
    }

    /// Adds files and folders from disk to `folder`. They are read from
    /// where they are when the archive is saved, not copied now.
    /// `clash`: what to do with the item of a name taken there.
    func add(_ urls: [URL], into folder: String, onClash clash: (String) -> Clash) {
        guard canEdit else { return }
        var items = editItems
        // Replaced items: a thumbnail of what was there is not theirs.
        var replaced: [String] = []
        do {
            for url in urls {
                var name = Self.windowsSafe(url.lastPathComponent)
                guard !Self.isJunk(name) else { continue }
                if takenNames(in: folder, items: items).contains(name.lowercased()) {
                    switch clash(name) {
                    case .merge:
                        var incoming: [TreeItem] = []
                        try Self.read(url, as: Self.joined(folder, name), into: &incoming)
                        Self.merge(incoming, into: &items, replaced: &replaced)
                        continue
                    case .replace:
                        let lower = name.lowercased()
                        guard let existing = names(in: folder, items: items).first(where: { $0.lowercased() == lower }) else {
                            preconditionFailure("\(name) is taken in \(folder) but no item there has it")
                        }
                        let old = Self.joined(folder, existing)
                        replaced.append(old)
                        items.removeAll { $0.path == old || $0.path.hasPrefix(old + "/") }
                    case .keepBoth:
                        name = freeName(name, isDir: url.hasDirectoryPath, in: folder, items: items)
                    }
                }
                try Self.read(url, as: Self.joined(folder, name), into: &items)
            }
        } catch {
            phase = .problem(Problem(title: String(localized: "Can’t add to \(Format.quoted(displayName))"),
                                     message: nil, detail: String(describing: error)))
            return
        }
        change(to: items, name: String(localized: "Add"))
        thumbnails.forget(replaced)
    }

    /// `url` and, for a folder, everything in it, as items at `path`.
    private static func read(_ url: URL, as path: String, into items: inout [TreeItem]) throws {
        let v = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
        let isDir = v.isDirectory == true && v.isSymbolicLink != true
        let mtime = v.contentModificationDate.map { Int64($0.timeIntervalSince1970) }
        items.append(TreeItem(path: path, isDir: isDir, size: isDir ? nil : UInt64(v.fileSize ?? 0), mtime: mtime,
                              entryIndex: nil, storedPath: nil, source: url, pending: true))
        guard isDir else { return }
        let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        for c in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = windowsSafe(c.lastPathComponent)
            guard !isJunk(name) else { continue }
            try read(c, as: joined(path, name), into: &items)
        }
    }

    /// Deletes `nodes` and what they hold. A folder left empty stays, as
    /// in Finder.
    func delete(_ nodes: [Node]) {
        guard canEdit, !nodes.isEmpty else { return }
        var items = editItems
        for n in nodes {
            items.removeAll { $0.path == n.path || $0.path.hasPrefix(n.path + "/") }
            let parent = n.parent
            if !parent.isEmpty && !items.contains(where: { $0.path == parent || $0.path.hasPrefix(parent + "/") }) {
                items.append(TreeItem(path: parent, isDir: true, size: nil, mtime: nil, entryIndex: nil, storedPath: nil))
            }
        }
        change(to: items, name: String(localized: "Delete"))
    }

    enum NameProblem: Error, Equatable {
        case empty
        /// A slash, or a name the archive's hidden Finder files use.
        case invalid
        /// Another item in the folder has it (ignoring case).
        case taken
    }

    /// Why `name` cannot be `node`'s new name, or nil when it can.
    func check(_ name: String, for node: Node) -> NameProblem? {
        let name = name.precomposedStringWithCanonicalMapping
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return .empty }
        if name.contains("/") || name == "." || name == ".." || Self.isJunk(name) { return .invalid }
        // A change of case of its own name is no clash.
        if name.lowercased() != node.name.lowercased(),
           takenNames(in: node.parent, items: editItems).contains(name.lowercased()) { return .taken }
        return nil
    }

    func rename(_ node: Node, to name: String) {
        let name = name.precomposedStringWithCanonicalMapping
        guard canEdit, name != node.name, check(name, for: node) == nil else { return }
        var items = editItems
        let new = Self.joined(node.parent, name)
        Self.relocate(&items, from: node.path, to: new)
        follow([(node.path, new)])
        change(to: items, name: String(localized: "Rename"), moves: [(node.path, new)])
    }

    /// Moves the item at `old`, and what it holds, to `new`, marked as not
    /// saved. A folder with no entry of its own gets one, to show it so.
    private static func relocate(_ items: inout [TreeItem], from old: String, to new: String) {
        var own = false
        for i in items.indices {
            if items[i].path == old {
                items[i].path = new
                items[i].pending = true
                own = true
            } else if items[i].path.hasPrefix(old + "/") {
                items[i].path = new + items[i].path.dropFirst(old.count)
            }
        }
        if !own { items.append(TreeItem(path: new, isDir: true, size: nil, mtime: nil, entryIndex: nil, storedPath: nil, pending: true)) }
    }

    /// What refers to moved items by path follows them: the selection, the
    /// open folders, the place shown, copies open in other apps.
    private func follow(_ moves: [(String, String)]) {
        let moved = { (p: String) -> String in
            for (old, new) in moves {
                if p == old { return new }
                if p.hasPrefix(old + "/") { return new + p.dropFirst(old.count) }
            }
            return p
        }
        selection = Set(selection.map(moved))
        cursor = cursor.map(moved)
        columnTrail = columnTrail.map(moved)
        if let key = levelKey {
            expanded = Set(expanded.map { k in
                k.hasPrefix(key + "\u{0}") ? key + "\u{0}" + moved(String(k.dropFirst(key.count + 1))) : k
            })
        }
        levels[levels.count - 1].folder = moved(levels[levels.count - 1].folder)
        let key = levels[levels.count - 1].key
        for copy in openedCopies where copy.level == key { copy.path = moved(copy.path) }
    }

    /// The items at `paths` that can go into `folder`: none inside another
    /// of them (it goes with that one), none into itself or a folder of its
    /// own, and, for a move, none already there.
    func movable(_ paths: [String], into folder: String, copy: Bool) -> [String] {
        let set = Set(paths)
        return paths.filter { p in
            var up = (p as NSString).deletingLastPathComponent
            while !up.isEmpty {
                if set.contains(up) { return false }
                up = (up as NSString).deletingLastPathComponent
            }
            if folder == p || folder.hasPrefix(p + "/") { return false }
            return copy || (p as NSString).deletingLastPathComponent != folder
        }
    }

    /// The names of `paths` already used in `folder` by other items.
    func clashes(moving paths: [String], into folder: String, copy: Bool) -> [Clashing] {
        let items = editItems
        let moving = movable(paths, into: folder, copy: copy)
        let own = Set(moving.map { $0.lowercased() })
        let taken = Set(names(in: folder, items: items).filter { !own.contains(Self.joined(folder, $0).lowercased()) }
            .map { $0.lowercased() })
        return moving.filter { p in
            // A copy into its own folder is named anew (“名称 副本”).
            !(copy && (p as NSString).deletingLastPathComponent == folder) && taken.contains((p as NSString).lastPathComponent.lowercased())
        }.map { p in
            let name = (p as NSString).lastPathComponent
            return Clashing(name: name, folders: current?.tree.node(at: p)?.isDir == true && isFolder(name, in: folder, items: items) == true)
        }
    }

    /// Moves the items at `paths` into `folder`, or with `copy` puts copies
    /// there: Option-drag and 复制 (⌘D). A copy in its own folder is named
    /// as Finder names one.
    /// `clash`: what to do with the item of a name taken there.
    func move(_ paths: [String], into folder: String, copy: Bool, onClash clash: (String) -> Clash) {
        guard canEdit else { return }
        let moving = movable(paths, into: folder, copy: copy)
        guard !moving.isEmpty else { return }
        var items = editItems
        var moves: [(String, String)] = []
        var made: [String] = []
        var replaced: [String] = []
        for p in moving {
            let isDir = current?.tree.node(at: p)?.isDir ?? false
            var name = (p as NSString).lastPathComponent
            let from = (p as NSString).deletingLastPathComponent
            var merging = false
            if copy && from == folder {
                name = copyName(name, isDir: isDir, in: folder, items: items)
            } else if let existing = names(in: folder, items: items).first(where: { $0.lowercased() == name.lowercased() }),
                      Self.joined(folder, existing) != p {
                switch clash(name) {
                case .merge where isDir && isFolder(existing, in: folder, items: items) == true:
                    merging = true
                case .replace, .merge:
                    let old = Self.joined(folder, existing)
                    replaced.append(old)
                    items.removeAll { $0.path == old || $0.path.hasPrefix(old + "/") }
                case .keepBoth:
                    name = freeName(name, isDir: isDir, in: folder, items: items)
                }
            }
            let target = Self.joined(folder, name)
            // What goes there: the item and what it holds, at their new paths.
            var going = items.filter { $0.path == p || $0.path.hasPrefix(p + "/") }.map { item -> TreeItem in
                var item = item
                item.path = target + item.path.dropFirst(p.count)
                if copy {
                    item.pending = true
                    // A folder's copy is a new folder; its files are copies of theirs.
                    if item.isDir { item.entryIndex = nil; item.storedPath = nil }
                } else if item.path == target {
                    item.pending = true
                }
                return item
            }
            // A folder with no entry of its own gets one, to show it moved.
            if !going.contains(where: { $0.path == target }) {
                going.append(TreeItem(path: target, isDir: true, size: nil, mtime: nil, entryIndex: nil, storedPath: nil, pending: true))
            }
            if !copy {
                items.removeAll { $0.path == p || $0.path.hasPrefix(p + "/") }
                moves.append((p, target))
                // A folder left empty stays, as in Finder.
                if !from.isEmpty && !items.contains(where: { $0.path == from || $0.path.hasPrefix(from + "/") }) {
                    items.append(TreeItem(path: from, isDir: true, size: nil, mtime: nil, entryIndex: nil, storedPath: nil))
                }
            }
            if merging {
                // The folder they came in goes into the one there: they are
                // what shows the move.
                for i in going.indices { going[i].pending = true }
                Self.merge(going, into: &items, replaced: &replaced)
            } else {
                items += going
            }
            made.append(target)
        }
        if !moves.isEmpty { follow(moves) }
        change(to: items, name: copy ? String(localized: "Copy") : String(localized: "Move"), moves: moves)
        thumbnails.forget(replaced)
        selection = Set(made)
        cursor = made.last
    }

    /// Finder's name for a copy beside its original: “名称 副本”, then
    /// “名称 副本 2”…
    private func copyName(_ name: String, isDir: Bool, in folder: String, items: [TreeItem]) -> String {
        let ext = isDir ? "" : (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        let base = String(localized: "\(stem) copy", comment: "Name of a copy of an item beside it, as Finder names one")
        return freeName(ext.isEmpty ? base : base + "." + ext, isDir: isDir, in: folder, items: items)
    }

    /// 复制 (⌘D): a copy of each item beside it.
    func duplicate(_ nodes: [Node]) {
        guard canEdit, !nodes.isEmpty else { return }
        var items = editItems
        var made: [String] = []
        for n in nodes where movable(nodes.map(\.path), into: n.parent, copy: true).contains(n.path) {
            let target = Self.joined(n.parent, copyName(n.name, isDir: n.isDir, in: n.parent, items: items))
            let inside = items.filter { $0.path == n.path || $0.path.hasPrefix(n.path + "/") }
            for var item in inside {
                item.path = target + item.path.dropFirst(n.path.count)
                item.pending = true
                if item.isDir { item.entryIndex = nil; item.storedPath = nil }
                items.append(item)
            }
            if !inside.contains(where: { $0.path == n.path }) {
                items.append(TreeItem(path: target, isDir: true, size: nil, mtime: nil, entryIndex: nil, storedPath: nil, pending: true))
            }
            made.append(target)
        }
        guard !made.isEmpty else { return }
        change(to: items, name: String(localized: "Duplicate"))
        selection = Set(made)
        cursor = made.last
    }

    /// Adds an empty folder to `folder`; returns its path, to rename it.
    @discardableResult
    func newFolder(in folder: String) -> String? {
        guard canEdit else { return nil }
        var items = editItems
        let name = freeName(String(localized: "untitled folder"), isDir: true, in: folder, items: items)
        let path = Self.joined(folder, name)
        items.append(TreeItem(path: path, isDir: true, size: nil, mtime: Int64(Date().timeIntervalSince1970),
                              entryIndex: nil, storedPath: nil, pending: true))
        change(to: items, name: String(localized: "New Folder"))
        selection = [path]
        cursor = path
        return path
    }

    // MARK: - Files opened in other apps

    /// Set by the workspace, where edits are made: a file opened from the
    /// archive and saved in its app can then be put back in.
    var watchesOpenedFiles = false
    /// Asks whether to put a changed copy back (更新压缩包中的“…”？): the
    /// item's name, and what 更新 runs. False when it cannot ask now (a
    /// sheet is up): the change is offered again later.
    var onOpenedFileChanged: ((String, @escaping () -> Void) -> Bool)?

    /// A copy opened in another app, and how it was when last offered.
    private final class OpenedCopy {
        var path: String
        /// The key of the archive it came from: put back there only.
        var level: String
        let url: URL
        var stamp: FileStamp
        /// The folder: an editor saving by putting a new file in place.
        let folderWatcher: DispatchSourceFileSystemObject
        /// The file: an editor writing into it. Made again for each new file.
        var fileWatcher: DispatchSourceFileSystemObject?

        init(path: String, level: String, url: URL, stamp: FileStamp, folderWatcher: DispatchSourceFileSystemObject) {
            self.path = path
            self.level = level
            self.url = url
            self.stamp = stamp
            self.folderWatcher = folderWatcher
        }

        func cancel() {
            folderWatcher.cancel()
            fileWatcher?.cancel()
        }
    }

    private var openedCopies: [OpenedCopy] = []

    /// Follows `url`, the copy of the item at `path`, for saves.
    private func watch(_ url: URL, as path: String) {
        guard watchesOpenedFiles, canEdit, let level = current?.key else { return }
        let stamp: FileStamp
        do {
            stamp = try FileStamp(url)
        } catch {
            // The copy opens all the same; only putting it back is lost.
            NSLog("Oru: cannot follow %@ for saves: %@", url.path, String(describing: error))
            return
        }
        guard let folderWatcher = watcher(for: url.deletingLastPathComponent(), events: .write) else { return }
        let copy = OpenedCopy(path: path, level: level, url: url, stamp: stamp, folderWatcher: folderWatcher)
        openedCopies.append(copy)
        watchFile(of: copy)
    }

    /// A watcher calling `openedCopiesChanged` on `events` at `url`; nil
    /// (logged) when it cannot be opened.
    private func watcher(for url: URL, events: DispatchSource.FileSystemEvent) -> DispatchSourceFileSystemObject? {
        let fd = Darwin.open(url.path, O_EVTONLY)
        guard fd >= 0 else {
            NSLog("Oru: cannot watch %@: %s", url.path, strerror(errno))
            return nil
        }
        let w = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: events, queue: .main)
        w.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.openedCopiesChanged() }
        }
        w.setCancelHandler { Darwin.close(fd) }
        w.resume()
        return w
    }

    /// Watches the file now at the copy's place, which a save by
    /// replacement has made a new one.
    private func watchFile(of copy: OpenedCopy) {
        copy.fileWatcher?.cancel()
        copy.fileWatcher = watcher(for: copy.url, events: [.write, .extend, .delete, .rename])
    }

    /// Offers each copy saved since it was last offered. Runs on every
    /// change seen, and again once the window can ask.
    func openedCopiesChanged() {
        for copy in openedCopies {
            // Mid-save the file may be briefly gone; the next event has it.
            guard let now = try? FileStamp(copy.url) else { continue }
            if now.inode != copy.stamp.inode { watchFile(of: copy) }
            guard now != copy.stamp else { continue }
            // Offered while its archive is shown, and again on its next change.
            guard canEdit, current?.key == copy.level, let node = current?.tree.node(at: copy.path), !node.isDir else { continue }
            // Already put back: saving reads it as it is then.
            if node.source == copy.url {
                copy.stamp = now
                continue
            }
            let url = copy.url
            guard let asked = onOpenedFileChanged?(node.name, { [weak self] in self?.putBack(url) }) else { return }
            if asked { copy.stamp = now }
        }
    }

    /// The copy edited in another app takes its item's place, as an edit.
    private func putBack(_ url: URL) {
        guard canEdit, let copy = openedCopies.first(where: { $0.url == url }), current?.key == copy.level,
              let i = editItems.firstIndex(where: { $0.path == copy.path && !$0.isDir }) else { return }
        let v: URLResourceValues
        do {
            v = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        } catch {
            phase = .problem(Problem(title: String(localized: "Can’t add to \(Format.quoted(displayName))"),
                                     message: nil, detail: String(describing: error)))
            return
        }
        var items = editItems
        items[i] = TreeItem(path: copy.path, isDir: false, size: v.fileSize.map(UInt64.init),
                            mtime: v.contentModificationDate.map { Int64($0.timeIntervalSince1970) },
                            entryIndex: nil, storedPath: nil, source: url, pending: true)
        change(to: items, name: String(localized: "Update"))
        thumbnails.forget([copy.path])
    }

    /// 复原: back to the archive as saved, edits dropped.
    func revert() {
        guard isEdited, case .browsing = phase else { return }
        let changed = Set(drafts.keys)
        drafts = [:]
        protection = nil
        undoManager.removeAllActions()
        showDrafts(changed: changed)
    }

    // MARK: - Saving

    /// Writes the edits: over the archive (`to` nil), which is replaced
    /// only once the edited copy is complete, or to `to` (存储为…), leaving
    /// the archive as it is. Edited archives inside it are written first,
    /// innermost first, each into the one around it.
    func save(to: URL? = nil) {
        guard canSave else {
            afterSave = nil
            return
        }
        if saveReturn == nil { saveReturn = location }
        let failed = { (message: String?, detail: String?) in
            self.afterSave = nil
            self.saveReturn = nil
            self.converting = nil
            self.phase = .problem(Problem(title: String(localized: "Can’t save \(Format.quoted(self.displayName))"),
                                          message: message, detail: detail))
        }
        // Added files are read where they were when added.
        for item in drafts.values.joined() where item.entryIndex == nil {
            guard let source = item.source else { continue }
            var st = stat()
            if lstat(source.path, &st) != 0 {
                failed(String(localized: "\(Format.quoted(source.lastPathComponent)) was moved or deleted."), source.path)
                return
            }
        }
        if to == nil {
            do {
                guard try archiveUnchanged() else {
                    failed(String(localized: "The archive was changed by another app."), nil)
                    return
                }
            } catch {
                failed(nil, String(describing: error))
                return
            }
        }
        let plan = savePlan()
        for key in plan {
            guard let l = level(at: key) else { preconditionFailure("an edited archive at \(key) was never read") }
            if needsPassword(l, plan: plan), l.password == nil {
                askPasswordToSave(at: key, to: to)
                return
            }
        }
        // Each archive is written whole beside the file it was read from
        // (the opened one beside its destination), the inner ones kept until
        // the opened one is written: about as large as now, plus what is added.
        do {
            let needs = try plan.map { key -> Need in
                guard let l = level(at: key) else { preconditionFailure("an edited archive at \(key) was never read") }
                let added = items(of: l).filter { $0.source != nil && !$0.isDir }.compactMap(\.size).reduce(0, +)
                let folder = key.isEmpty ? (to ?? archiveURL).deletingLastPathComponent() : l.url.deletingLastPathComponent()
                return Need(folder: folder, bytes: try Self.fileSize(l.url) + added)
            }
            if let short = try Self.shortfall(needs) {
                failed(Self.lowSpace(short), nil)
                return
            }
        } catch {
            failed(nil, String(describing: error))
            return
        }
        write(plan, to: to)
    }

    /// Bytes about to be written into a folder.
    private struct Need {
        let folder: URL
        let bytes: UInt64
    }

    /// The first disk among `needs` without room for what they write
    /// there and `Engine.spaceFloor` more: what is needed, and what is free.
    nonisolated private static func shortfall(_ needs: [Need]) throws -> (needed: UInt64, free: UInt64)? {
        var disks: [URL: (needed: UInt64, free: UInt64)] = [:]
        for n in needs {
            let v = try n.folder.resourceValues(forKeys: [.volumeURLKey, .volumeAvailableCapacityForImportantUsageKey])
            guard let disk = v.volume, let free = v.volumeAvailableCapacityForImportantUsage else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: n.folder.path,
                                                               NSLocalizedDescriptionKey: "the free space of its disk is not known"])
            }
            disks[disk, default: (Engine.spaceFloor, UInt64(max(free, 0)))].needed += n.bytes
        }
        return disks.values.first { $0.free < $0.needed }
    }

    nonisolated private static func lowSpace(_ s: (needed: UInt64, free: UInt64)) -> String {
        String(localized: "This needs about \(Format.size(s.needed)) of free space, and only \(Format.size(s.free)) is left.")
    }

    nonisolated private static func fileSize(_ url: URL) throws -> UInt64 {
        guard let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        return size.uint64Value
    }

    /// The archives a save writes, innermost first: each edited one and
    /// every one it is inside, the opened file last.
    private func savePlan() -> [String] {
        var keys: Set<String> = [""]
        for var k in drafts.keys {
            while let parent = Self.parentKey(of: k) {
                keys.insert(k)
                k = parent
            }
        }
        let depth = { (k: String) in k.isEmpty ? 0 : k.components(separatedBy: "\u{1}").count }
        return keys.sorted { depth($0) > depth($1) }
    }

    /// Writing `level` needs its password. A ZIP's entries are copied
    /// without being decrypted: its password is needed only to encrypt
    /// added files alike (an archive inside it written anew is one), or
    /// to read every entry for a new password. A 7z may repack encrypted
    /// blocks, so it needs the password for any edit.
    private func needsPassword(_ level: Level, plan: [String]) -> Bool {
        guard level.info.needsPassword else { return false }
        guard level.info.format == "zip" else { return true }
        let addsData = items(of: level).contains { $0.source != nil && !$0.isDir }
            || plan.contains { Self.parentKey(of: $0) == level.key }
        return addsData || level.key.isEmpty && protection != nil
    }

    /// Asks for the password of the archive at `key`, shown for it, and
    /// saves once it is given.
    private func askPasswordToSave(at key: String, to: URL?) {
        pending = .save(to: to)
        if current?.key == key {
            phase = .password(wrong: false)
        } else if levels.contains(where: { $0.key == key }) {
            stepOut(to: key)
            phase = .password(wrong: false)
        } else {
            passwordOnArrival = true
            remember()
            travel(to: Location(nested: key.components(separatedBy: "\u{1}"), folder: ""))
        }
    }

    /// What writing `level` asks of the engine: its items as edited, an
    /// archive inside it written anew (`written`, by key) in place of its entry.
    private func request(for level: Level, plan: [String], written: [String: URL]) -> UpdateRequest {
        var request = UpdateRequest(items: [], password: needsPassword(level, plan: plan) ? level.password : nil,
                                    protection: level.key.isEmpty ? protection : nil)
        var kept = Set<UInt32>()
        for item in items(of: level) {
            if let i = item.entryIndex, item.source == nil, let new = written[Self.key(item.path, in: level.key)] {
                precondition(self.level(at: Self.key(item.path, in: level.key))?.origin == i,
                             "\(item.path) was written from another entry than the one it holds")
                request.items.append(.add(source: new.path, path: item.path))
            } else if let i = item.entryIndex {
                // An entry shown twice (a copy made in the archive): kept once, copied once more.
                request.items.append(kept.insert(i).inserted ? .keep(index: i, path: item.path) : .copy(index: i, path: item.path))
            } else if let source = item.source, !item.isDir {
                request.items.append(.add(source: source.path, path: item.path))
            } else if item.isDir {
                request.items.append(.folder(path: item.path))
            }
        }
        return request
    }

    /// Writes the archives of `plan` in turn: each nested one beside the
    /// copy it was read from, then the opened file (see `didWrite`).
    private func write(_ plan: [String], to: URL?) {
        phase = .saving(0)
        preview.stop()
        thumbnails.hold()
        Task { @MainActor [self] in
            var written: [String: URL] = [:]
            // The copies of nested archives, once the archive around them has read them or failed.
            let discard = {
                for url in written.values {
                    do {
                        try FileManager.default.removeItem(at: url)
                    } catch {
                        NSLog("Oru: could not remove %@: %@", url.path, error.localizedDescription)
                    }
                }
            }
            for (n, key) in plan.enumerated() {
                guard let l = self.level(at: key) else { preconditionFailure("an edited archive at \(key) was never read") }
                let request = self.request(for: l, plan: plan, written: written)
                let share = Double(plan.count)
                let sink = ProgressSink(onProgress: { [weak self] p in
                    Task { @MainActor in
                        guard let self, case .saving = self.phase else { return }
                        self.phase = .saving((Double(n) + p) / share)
                    }
                })
                self.sink = sink
                let handle = l.handle
                let r = await Task.detached(priority: .userInitiated) {
                    Result { try Engine.update(handle, request, sink: sink) }
                }.value
                sink.markFinished()
                // 取消 between two archives: the next is not begun.
                if case .success(let result) = r, !key.isEmpty, !sink.isCancelled {
                    written[key] = URL(fileURLWithPath: result.output)
                    continue
                }
                if case .success(let result) = r, !key.isEmpty {
                    written[key] = URL(fileURLWithPath: result.output)
                    discard()
                    self.thumbnails.release()
                    self.sink = nil
                    self.afterSave = nil
                    self.saveReturn = nil
                    self.converting = nil
                    self.phase = .browsing
                    return
                }
                discard()
                self.didWrite(r, to: to, at: key)
                return
            }
        }
    }

    // MARK: - Saving as

    /// What 存储为… writes, as the compress panel chose it.
    struct SaveAsPlan {
        enum Password { case none, current, new(String) }
        var target: URL
        var format: CompressRequest.Format
        var level: CompressRequest.Level
        /// `current`: the one the archive has now, or will have once saved.
        var password: Password
        var encryption: CompressRequest.Encryption
        var encryptNames: Bool
        var volumeSize: UInt64?
        var keepMacMetadata: Bool
        var windowsNames: Bool
        /// The archive's own format and settings: what it holds is carried
        /// over as stored, not compressed anew.
        var keepsData: Bool
    }

    /// 存储为… applies: from wherever the window is, edited or not, and to
    /// any archive, those that cannot be edited included.
    var canSaveAs: Bool { isBrowsingNow && !levels.isEmpty }

    /// The format the opened file is written in as it is: its own, when
    /// this app can edit it, or a whole tar, which is only ever copied.
    var ownFormat: CompressRequest.Format? {
        guard let root = levels.first, root.info.editable || root.info.format.hasPrefix("tar") && root.info.volumes <= 1 else { return nil }
        return CompressRequest.Format(rawValue: root.info.format)
    }

    /// The archive, saved, has a password: a new one set, else its own.
    var hasPassword: Bool { protection.map { $0.password != nil } ?? (levels.first?.info.needsPassword == true) }

    /// 存储为…: the archive as shown, written as `plan` says. Kept as
    /// stored, it is saved as edits are (or copied, with none); otherwise
    /// it is made anew from what it holds, the edits saved first.
    func saveAs(_ plan: SaveAsPlan) {
        guard canSaveAs, let root = levels.first else { return }
        if plan.keepsData {
            precondition(plan.format == ownFormat, "kept as stored in another format than the archive's own")
            if plan.target == archiveURL {
                if isEdited { save() }
            } else if isEdited {
                save(to: plan.target)
            } else {
                copy(to: plan.target)
            }
            return
        }
        if isEdited {
            // Saved as edits are, in the archive's own format, then made anew.
            converting = plan
            save(to: windowTemps.newFolder().appendingPathComponent(archiveURL.lastPathComponent))
            return
        }
        if root.info.needsPassword, root.password == nil {
            // The opened file's password: asked for, and kept, there.
            stepOut(to: "")
            pending = .saveAs(plan)
            phase = .password(wrong: false)
            return
        }
        convert(root.handle, info: root.info, password: root.password, plan: plan, source: archiveURL, scratch: nil)
    }

    /// 存储为… unedited, kept as stored: the file itself, copied.
    private func copy(to url: URL) {
        let source = archiveURL
        let title = String(localized: "Can’t save \(Format.quoted(displayName))")
        do {
            if let short = try Self.shortfall([Need(folder: url.deletingLastPathComponent(), bytes: try Self.fileSize(source))]) {
                phase = .problem(Problem(title: title, message: Self.lowSpace(short), detail: nil))
                return
            }
        } catch {
            phase = .problem(Problem(title: title, message: nil, detail: String(describing: error)))
            return
        }
        phase = .saving(0)
        Task.detached(priority: .userInitiated) {
            // Beside the target, so that replacing it is one rename.
            let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
            let r = Result {
                try FileManager.default.copyItem(at: source, to: temp)
                try Self.place(temp, over: url, keepingFrom: source)
            }
            await MainActor.run {
                switch r {
                case .success:
                    self.phase = .browsing
                    self.onSavedAs?(url)
                case .failure(let e):
                    if FileManager.default.fileExists(atPath: temp.path) { Self.remove(temp) }
                    self.phase = .problem(Problem(title: title, message: nil, detail: String(describing: e)))
                }
            }
        }
    }

    nonisolated private static func remove(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            NSLog("Oru: could not remove %@: %@", url.path, error.localizedDescription)
        }
    }

    /// The edits written to `written` for 存储为…: read with the password
    /// they were written with, then made anew.
    private func convertWritten(_ written: URL, plan: SaveAsPlan) {
        let password = protection.map(\.password) ?? levels.first?.password
        phase = .loading
        Task.detached(priority: .userInitiated) {
            let r = Result { try Engine.open(written, password: password) }
            await MainActor.run {
                switch r {
                case .success(let (handle, info)):
                    self.convert(handle, info: info, password: password, plan: plan, source: written,
                                 scratch: written.deletingLastPathComponent())
                case .failure(let e):
                    Self.remove(written.deletingLastPathComponent())
                    self.phase = .problem(Problem(title: String(localized: "Can’t save \(Format.quoted(self.displayName))"),
                                                  message: nil, detail: String(describing: e)))
                }
            }
        }
    }

    /// Makes the archive `handle` reads, with `password`, anew as `plan`
    /// says: every file extracted to a temporary folder, then compressed
    /// as 压缩 does, into a folder beside the target and moved there.
    /// `source`: the file read (a split one's first part); `scratch`: a
    /// folder of the window's to remove after.
    private func convert(_ handle: ArchiveHandle, info: ArchiveInfo, password: String?, plan: SaveAsPlan, source: URL, scratch: URL?) {
        let newPassword: String?
        switch plan.password {
        case .none: newPassword = nil
        case .current:
            precondition(password != nil, "the current password kept for an archive read without one")
            newPassword = password
        case .new(let p): newPassword = p
        }
        let title = String(localized: "Can’t save \(Format.quoted(displayName))")
        let extracted = windowTemps.newFolder()
        // Everything extracted, then the new archive, about as large as the
        // one read (a split one's parts taken as its first). Sizes not
        // recorded count as nothing: the extraction itself stops short of
        // a full disk.
        do {
            if let short = try Self.shortfall([Need(folder: extracted, bytes: info.totalSize ?? 0),
                                               Need(folder: plan.target.deletingLastPathComponent(),
                                                    bytes: try Self.fileSize(source) * UInt64(info.volumes))]) {
                if let scratch { Self.remove(scratch) }
                Self.remove(extracted)
                phase = .problem(Problem(title: title, message: Self.lowSpace(short), detail: nil))
                return
            }
        } catch {
            if let scratch { Self.remove(scratch) }
            Self.remove(extracted)
            phase = .problem(Problem(title: title, message: nil, detail: String(describing: error)))
            return
        }
        let staging: URL
        do {
            staging = try Placement.makeCompressStaging(for: plan.target)
        } catch {
            if let scratch { Self.remove(scratch) }
            phase = .problem(Problem(title: title, message: nil, detail: String(describing: error)))
            return
        }
        let request = CompressRequest(
            sources: [], output: staging.appendingPathComponent(plan.target.lastPathComponent).path, format: plan.format,
            password: newPassword,
            encryption: plan.format == .zip && newPassword != nil ? plan.encryption : nil,
            encryptNames: plan.format == .sevenZ && newPassword != nil && plan.encryptNames,
            volumeSize: plan.volumeSize, level: plan.level, keepMacMetadata: plan.keepMacMetadata,
            windowsNames: plan.windowsNames,
            // Only ZIP has a place for it.
            comment: plan.format == .zip ? info.comment : nil)
        let original = archiveURL
        phase = .saving(0)
        preview.stop()
        thumbnails.hold()
        Task { @MainActor [self] in
            let half = { (n: Double) in
                ProgressSink(onProgress: { [weak self] p in
                    Task { @MainActor in
                        guard let self, case .saving = self.phase else { return }
                        self.phase = .saving((n + p) / 2)
                    }
                })
            }
            let extracting = half(0)
            self.sink = extracting
            let extract = ExtractRequest(indices: nil, dest: extracted.path, stripPrefix: "", password: password,
                                         quarantineFrom: nil, renameCaseCollisions: false)
            let read: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
                Result {
                    // The new archive would give its files checksums that match.
                    guard try !Engine.extract(handle, extract, sink: extracting).unsure else {
                        throw EngineError(.other, "the checksum at the end of the archive does not match")
                    }
                }
            }.value
            extracting.markFinished()
            var r: Result<URL, Error>
            switch read {
            case .failure(let e):
                r = .failure(e)
            case .success where extracting.isCancelled:
                // 取消 as the extraction ended: compressing is not begun.
                r = .failure(CancellationError())
            case .success:
                let compressing = half(1)
                self.sink = compressing
                r = await Task.detached(priority: .userInitiated) {
                    Result {
                        var req = request
                        req.sources = try FileManager.default.contentsOfDirectory(at: extracted, includingPropertiesForKeys: nil)
                            .map(\.path).sorted()
                        let written = try Engine.compress(req, sink: compressing).outputs.map { URL(fileURLWithPath: $0) }
                        // The archive, or each of its volumes, beside the target.
                        let folder = plan.target.deletingLastPathComponent()
                        for w in written {
                            try Self.place(w, over: folder.appendingPathComponent(w.lastPathComponent), keepingFrom: original)
                        }
                        // Parts of the split archive written over (the one
                        // saved, still read, was not trashed first) past the new last.
                        if plan.volumeSize != nil {
                            var n = written.count + 1
                            while true {
                                let old = plan.target.appendingPathExtension(String(format: "%03d", n))
                                guard FileManager.default.fileExists(atPath: old.path) else { break }
                                try FileManager.default.trashItem(at: old, resultingItemURL: nil)
                                n += 1
                            }
                        }
                        guard let first = written.first else { preconditionFailure("compressing wrote nothing") }
                        return folder.appendingPathComponent(first.lastPathComponent)
                    }
                }.value
                compressing.markFinished()
            }
            for dir in [extracted, staging] + (scratch.map { [$0] } ?? []) { Self.remove(dir) }
            self.thumbnails.release()
            self.sink = nil
            self.didConvert(r, plan: plan, reread: scratch == nil)
        }
    }

    /// `reread`: the opened file was read, so a password refused is asked
    /// for again; a copy of the edits was read with the one it was written with.
    private func didConvert(_ r: Result<URL, Error>, plan: SaveAsPlan, reread: Bool) {
        let title = String(localized: "Can’t save \(Format.quoted(displayName))")
        switch r {
        case .success(let url):
            phase = .browsing
            onSavedAs?(url)
        case .failure(let e as EngineError) where e.kind == .cancelled:
            phase = .browsing
        case .failure(is CancellationError):
            phase = .browsing
        case .failure(let e as EngineError) where reread && (e.kind == .needPassword || e.kind == .wrongPassword):
            levels[0].password = nil
            stepOut(to: "")
            pending = .saveAs(plan)
            phase = .password(wrong: e.kind == .wrongPassword)
        case .failure(let e as EngineError):
            let detail = [e.kind.rawValue, e.detail].compactMap { $0 }.joined(separator: ": ")
            let message: String? = switch e.kind {
            case .diskFull: String(localized: "There isn’t enough disk space.")
            case .nameCollision: String(localized: "Two items would have the same name.")
            default: nil
            }
            phase = .problem(Problem(title: title, message: message, detail: detail))
        case .failure(let e):
            phase = .problem(Problem(title: title, message: nil, detail: String(describing: e)))
        }
    }

    // MARK: - Read-only archives

    /// Edits are refused only because the opened file's format cannot be
    /// written: 存储为 ZIP or 7z is the way to edit it.
    var explainsReadOnly: Bool { isBrowsingNow && levels.first?.info.editable == false }

    /// Says so above the list, once an edit is refused, until closed.
    @Published private(set) var readOnlyHint = false
    private var readOnlyHintClosed = false

    /// An edit was tried where edits are refused.
    func explainReadOnly() {
        guard explainsReadOnly, !readOnlyHintClosed, !readOnlyHint else { return }
        readOnlyHint = true
    }

    func closeReadOnlyHint() {
        readOnlyHint = false
        readOnlyHintClosed = true
    }

    /// The archive is still the file that was read.
    private func archiveUnchanged() throws -> Bool {
        guard let opened = openedStamp else { preconditionFailure("saving an archive that was never read") }
        return try opened.get() == FileStamp(archiveURL)
    }

    /// `key`: the archive the engine was writing, the opened file once
    /// those inside it are written.
    private func didWrite(_ r: Result<UpdateResult, Error>, to: URL?, at key: String) {
        thumbnails.release()
        sink = nil
        // Anything but success leaves the edits for the user to see.
        if case .failure(let e) = r {
            afterSave = nil
            // Asking for a password goes on with the save.
            let kind = (e as? EngineError)?.kind
            if kind != .needPassword && kind != .wrongPassword {
                saveReturn = nil
                converting = nil
            }
        }
        let title = String(localized: "Can’t save \(Format.quoted(displayName))")
        let written: URL
        switch r {
        case .success(let result):
            written = URL(fileURLWithPath: result.output)
        case .failure(let e as EngineError) where e.kind == .cancelled:
            phase = .browsing
            return
        case .failure(let e as EngineError) where e.kind == .needPassword || e.kind == .wrongPassword:
            if let i = levels.firstIndex(where: { $0.key == key }) { levels[i].password = nil }
            if let id = level(at: key)?.identity { opened[id]?.password = nil }
            askPasswordToSave(at: key, to: to)
            if case .password = phase { phase = .password(wrong: e.kind == .wrongPassword) }
            return
        case .failure(let e as EngineError):
            let detail = [e.kind.rawValue, e.detail].compactMap { $0 }.joined(separator: ": ")
            switch e.kind {
            case .nameCollision:
                phase = .problem(Problem(title: title, message: String(localized: "Two items would have the same name."), detail: detail))
            case .diskFull:
                phase = .problem(Problem(title: title, message: String(localized: "There isn’t enough disk space."), detail: detail))
            case .serviceLost, .handleLost:
                // The archive's handle died with the service: nothing in this window works now.
                // What it was writing stays beside the archive, decrypted files
                // included while a password changes: removed here.
                // A nested archive's is in the window's temporary folder, removed with it.
                let leftovers = key.isEmpty ? Self.removeLeftovers(beside: archiveURL) : []
                phase = .problem(Problem(title: title, message: String(localized: "Open this archive again."),
                                         detail: ([detail] + leftovers).joined(separator: "\n"), closesWindow: true))
            default:
                phase = .problem(Problem(title: title, message: nil, detail: detail))
            }
            return
        case .failure(let e):
            phase = .problem(Problem(title: title, message: nil, detail: String(describing: e)))
            return
        }
        let target = to ?? archiveURL
        do {
            // Checked again: the archive may have changed while the copy was written.
            if to == nil, try !archiveUnchanged() {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "the archive changed while saving"])
            }
            try Self.place(written, over: target, keepingFrom: archiveURL)
        } catch {
            do {
                try FileManager.default.removeItem(at: written)
            } catch {
                NSLog("Oru: could not remove %@: %@", written.path, error.localizedDescription)
            }
            afterSave = nil
            saveReturn = nil
            converting = nil
            phase = .problem(Problem(title: title, message: nil, detail: String(describing: error)))
            return
        }
        if let to {
            saveReturn = nil
            // The edits, written in the archive's own format to be made anew in another.
            if let plan = converting {
                converting = nil
                convertWritten(to, plan: plan)
                return
            }
            // The archive is as it was; the copy opens in its own window.
            phase = .browsing
            onSavedAs?(to)
            return
        }
        reopenSaved()
    }

    /// Removes what an engine that has ended left beside `archive` while
    /// saving: its hidden ".<name>.<pid>.<n>.partial" copy or staging
    /// folder (compress.rs tempfile_in). A live engine's are left alone.
    /// Returns what could not be removed, for the problem's details.
    nonisolated static func removeLeftovers(beside archive: URL) -> [String] {
        let dir = archive.deletingLastPathComponent()
        let prefix = "." + archive.lastPathComponent + "."
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        } catch {
            return ["could not look for leftovers in \(dir.path): \(error)"]
        }
        var failures: [String] = []
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".partial") {
            let parts = name.dropFirst(prefix.count).dropLast(".partial".count).split(separator: ".")
            guard parts.count == 2, let pid = pid_t(parts[0]), Int(parts[1]) != nil else { continue }
            guard !isRunning(pid) else { continue }
            do {
                try FileManager.default.removeItem(at: dir.appendingPathComponent(name))
            } catch {
                failures.append("could not remove \(name): \(error.localizedDescription)")
            }
        }
        return failures
    }

    /// `pid` is a process that has not ended. One just killed is still
    /// listed while it exits (P_WEXIT), then as a zombie until it is
    /// reaped; kill(pid, 0) counts both as running, and a lost connection
    /// is reported while the process is still exiting.
    nonisolated private static func isRunning(_ pid: pid_t) -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else {
            preconditionFailure("sysctl for pid \(pid): \(String(cString: strerror(errno)))")
        }
        return size > 0 && info.kp_proc.p_stat != SZOMB && info.kp_proc.p_flag & P_WEXIT == 0
    }

    /// Opens the copy saved as, in place of this window (set by the window).
    var onSavedAs: ((URL) -> Void)?
    /// Run once the edits are saved over the archive and it is read again
    /// (the window closing, the app quitting); dropped if saving fails.
    var afterSave: (() -> Void)?
    /// Asks the window to add dropped files: it settles name clashes first.
    var onAddRequest: (([URL], String) -> Void)?
    /// Asks the window to move (or, true, copy) items into a folder, after
    /// settling name clashes.
    var onMoveRequest: (([String], String, Bool) -> Void)?
    /// Files dropped on the mini window, added once the workspace it
    /// expands into is up.
    var pendingAdd: (urls: [URL], folder: String)?
    /// The list view's row to rename in place, set by 重命名.
    @Published var renaming: String?
    /// Asks the window to rename the item at a path (a context menu's 重命名).
    var onRenameRequest: ((String) -> Void)?
    /// 粘贴 into a folder, from the menu of its empty space.
    var onPasteRequest: ((String) -> Void)?

    /// Moves `written` to `target` in one step. Replacing the archive, the
    /// new file takes the old one's extended attributes (quarantine, Finder
    /// tags) and permissions; only its contents and dates are new. Anywhere
    /// else it takes the quarantine alone: what it holds came from there.
    nonisolated private static func place(_ written: URL, over target: URL, keepingFrom original: URL) throws {
        let fm = FileManager.default
        if target != original { try copyQuarantine(from: original, to: written) }
        if target == original {
            let attrs = try fm.attributesOfItem(atPath: original.path)
            var keep: [FileAttributeKey: Any] = [:]
            for key in [FileAttributeKey.posixPermissions, .creationDate] { keep[key] = attrs[key] }
            try fm.setAttributes(keep, ofItemAtPath: written.path)
            guard copyfile(original.path, written.path, nil, copyfile_flags_t(COPYFILE_XATTR)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            // copyfile writes the quarantine afresh (new time, no agent):
            // the original's is copied as it is.
            try copyQuarantine(from: original, to: written)
            guard Darwin.rename(written.path, target.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else if fm.fileExists(atPath: target.path) {
            // 存储为… onto a file the save panel already asked to replace.
            _ = try fm.replaceItemAt(target, withItemAt: written)
        } else {
            try fm.moveItem(at: written, to: target)
        }
    }

    /// Gives `file` the quarantine of `original`, as it is, if it has one.
    nonisolated private static func copyQuarantine(from original: URL, to file: URL) throws {
        let qtn = "com.apple.quarantine"
        let size = getxattr(original.path, qtn, nil, 0, 0, XATTR_NOFOLLOW)
        if size >= 0 {
            var value = [UInt8](repeating: 0, count: size)
            guard getxattr(original.path, qtn, &value, size, 0, XATTR_NOFOLLOW) == size,
                  setxattr(file.path, qtn, value, size, 0, XATTR_NOFOLLOW) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } else if errno != ENOATTR {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// After saving over the archive: it is read again, the edits are now
    /// what it holds, and the place and selection stay.
    private func reopenSaved() {
        guard let old = levels.first else { return }
        phase = .loading
        let url = archiveURL
        // A new password saved is the one that reads the archive now.
        let changed = protection
        let password = changed == nil ? old.password : changed?.password
        // Back where 存储 was chosen, inside nested archives too.
        let back = saveReturn ?? location
        saveReturn = nil
        Task.detached(priority: .userInitiated) {
            let stamp = Result { try FileStamp(url) }
            let r = Result { try Engine.open(url, password: password) }
            let fp = Result { try PasswordStore.fingerprint(of: url) }
            await MainActor.run {
                switch r {
                case .success(let (handle, info)):
                    self.openedStamp = stamp
                    var l = Level(url: url, identity: "", title: old.title, handle: handle, info: info,
                                  tree: Tree(entries: info.entries), password: password, fromBook: changed == nil && old.fromBook)
                    l.folder = back.nested.isEmpty ? back.folder : old.folder
                    while !l.folder.isEmpty && l.tree.node(at: l.folder) == nil {
                        l.folder = (l.folder as NSString).deletingLastPathComponent
                    }
                    self.drafts = [:]
                    self.protection = nil
                    self.undoManager.removeAllActions()
                    // Nested archives read from the old file: entries numbered anew.
                    self.opened = [:]
                    self.levels = [l]
                    let gone = self.selection.filter { l.tree.node(at: $0) == nil }
                    if !gone.isEmpty { self.selection.subtract(gone) }
                    self.thumbnails.reset()
                    self.revision += 1
                    self.phase = .browsing
                    if let changed {
                        self.replacePassword(with: changed.password, fingerprint: try? fp.get())
                    } else {
                        self.movePassword(to: try? fp.get())
                        // Saving proved a password typed with 记住密码 on.
                        self.rememberIfAsked(password)
                    }
                    if let p = self.pendingProblem {
                        self.pendingProblem = nil
                        self.phase = .problem(p)
                    }
                    let then = self.afterSave
                    self.afterSave = nil
                    if let then {
                        then()
                    } else if !back.nested.isEmpty, case .browsing = self.phase {
                        self.travel(to: back)
                    }
                case .failure(let e):
                    self.phase = .problem(Self.problem(for: e, name: self.displayName, archive: url))
                }
            }
        }
    }

    // MARK: - Renaming and moving the archive

    /// The archive file can be renamed or moved: one file (moving the
    /// first part of a split would leave the others behind), with nothing
    /// under way.
    var canRelocate: Bool {
        guard case .browsing = phase, let root = levels.first else { return false }
        // A disk image is mounted from where it is.
        // One that is damaged would not open again at its new place.
        return root.info.volumes == 1 && root.disk == nil && !root.salvaged
    }

    /// Renames or moves the archive file to `url`, which must not exist,
    /// then reads it there: the engine writes saved edits beside the file it
    /// read. Edits not yet saved, nested archives and the place shown stay.
    func relocate(to url: URL) {
        precondition(canRelocate, "relocating while the archive cannot be")
        precondition(!Placement.exists(url), "relocating over \(url.path)")
        guard let old = levels.first else { return }
        let from = archiveURL
        let title = String(localized: "Can’t move \(Format.quoted(displayName))")
        do {
            try FileManager.default.moveItem(at: from, to: url)
        } catch {
            phase = .problem(Problem(title: title, message: nil, detail: String(describing: error)))
            return
        }
        archiveURL = url
        Preferences.setViewMode(viewMode.rawValue, for: url)
        phase = .loading
        let password = old.password
        Task.detached(priority: .userInitiated) {
            let stamp = Result { try FileStamp(url) }
            let r = Result { try Engine.open(url, password: password) }
            await MainActor.run {
                switch r {
                // The edits name entries by index: the file read again must
                // list them as before, which only a different reading of its
                // name (a split's .001) could change, and the window refuses.
                case .success(let (_, info)) where info.entries.map(\.path) != old.info.entries.map(\.path)
                    || info.editable != old.info.editable:
                    self.phase = .problem(Problem(title: title, message: String(localized: "Open this archive again."),
                                                  detail: "\(url.path) lists differently after the move", closesWindow: true))
                case .success(let (handle, info)):
                    self.openedStamp = stamp
                    var l = Level(url: url, identity: "", title: url.lastPathComponent, handle: handle, info: info,
                                  tree: old.tree, password: password, fromBook: old.fromBook)
                    l.folder = self.levels[0].folder
                    self.levels[0] = l
                    self.phase = .browsing
                case .failure(let e):
                    // The file has moved; the handle read at the old place
                    // would write a save beside it.
                    self.phase = .problem(Problem(title: title, message: String(localized: "Open this archive again."),
                                                  detail: String(describing: e), closesWindow: true))
                }
            }
        }
    }

    /// A new password was saved: a remembered one gives way to it, under
    /// the new contents, or is forgotten with the password gone. One typed
    /// with 记住密码 on is the old password now, so it is not saved.
    private func replacePassword(with new: String?, fingerprint newFingerprint: String?) {
        let old = fingerprint
        fingerprint = newFingerprint
        unsavedPassword = nil
        guard storedPassword != nil, let old else { return }
        let title = String(localized: "Can’t remember the password for \(Format.quoted(displayName))")
        do {
            try PasswordStore.forget(old)
            storedPassword = nil
            guard let new else { return }
            guard let fp = newFingerprint else {
                phase = .problem(Problem(title: title, message: nil, detail: "the saved archive could not be read"))
                return
            }
            try PasswordStore.save(new, for: fp, archiveName: displayName)
            storedPassword = new
        } catch {
            phase = .problem(Problem(title: title, message: nil, detail: String(describing: error)))
        }
    }

    /// A remembered password is kept under the archive's contents, which
    /// saving changed: it moves to the new contents.
    private func movePassword(to newFingerprint: String?) {
        let old = fingerprint
        fingerprint = newFingerprint
        guard let pw = storedPassword, let old else { return }
        guard let new = newFingerprint else {
            phase = .problem(Problem(title: String(localized: "Can’t remember the password for \(Format.quoted(displayName))"),
                                     message: nil, detail: "the saved archive could not be read"))
            return
        }
        do {
            try PasswordStore.save(pw, for: new, archiveName: displayName)
            try PasswordStore.forget(old)
        } catch {
            phase = .problem(Problem(title: String(localized: "Can’t remember the password for \(Format.quoted(displayName))"),
                                     message: nil, detail: String(describing: error)))
        }
    }

    // MARK: - Error copy

    /// Title says what happened; the message gives the cause in one sentence
    /// when it is known; technical detail goes under "显示详细信息".
    /// Archives the engine service has already crashed on in this run.
    private static var crashedOn: Set<URL> = []

    /// `archive` is the archive the user opened (not a nested one), to tell
    /// a first engine crash from a repeat.
    static func problem(for error: Error, name: String, archive: URL) -> Problem {
        let title = String(localized: "Can’t extract \(Format.quoted(name))")
        guard let e = error as? EngineError else {
            return Problem(title: title, message: nil, detail: String(describing: error))
        }
        let detail = [e.kind.rawValue, e.detail].compactMap { $0 }.joined(separator: ": ")
        switch e.kind {
        case .truncated:
            return Problem(title: title, message: String(localized: "The archive is incomplete. It may still be downloading."), detail: detail)
        case .missingVolume:
            let vol = (e.detail?.isEmpty == false) ? Format.quoted((e.detail! as NSString).lastPathComponent) : ""
            return Problem(title: String(localized: "Missing part \(vol)"), message: String(localized: "Put it in the folder with the other parts and try again."), detail: detail)
        case .unsupported:
            return Problem(title: title, message: String(localized: "This file’s format isn’t recognized."), detail: detail)
        case .unsafePath:
            return Problem(title: title, message: String(localized: "Some files in the archive would land outside the destination folder."), detail: detail)
        case .nameCollision:
            return Problem(title: title, message: String(localized: "Two files in the archive differ only in case and can’t share a folder."), detail: detail)
        case .diskFull:
            return Problem(title: title, message: String(localized: "There isn’t enough disk space."), detail: detail)
        case .serviceLost:
            // The service ended mid-call: a decoder bug, or the process was
            // killed. Damage alone yields an engine error, not a crash, so
            // only a repeat on the same archive points at the archive.
            if crashedOn.contains(archive) {
                return Problem(title: title, message: String(localized: "This archive can’t be processed."), detail: detail, closesWindow: true)
            }
            crashedOn.insert(archive)
            return Problem(title: title, message: String(localized: "Something went wrong while extracting. Open the archive again to retry."), detail: detail, closesWindow: true)
        case .handleLost:
            // The engine crashed on another archive; this one is intact but
            // its handle died with that process.
            return Problem(title: title, message: String(localized: "Open this archive again."), detail: detail, closesWindow: true)
        case .needPassword, .wrongPassword, .cancelled, .other:
            return Problem(title: title, message: nil, detail: detail)
        }
    }
}

/// Temporary copies live under one folder that is removed at quit.
enum TempFiles {
    static let root: URL = FileManager.default.temporaryDirectory.appendingPathComponent("Oru", isDirectory: true)

    static func newFolder() -> URL {
        let url = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            fatalError("cannot create temporary folder \(url.path): \(error)")
        }
        return url
    }

}

/// Temporary folders owned by one window, created on any thread.
final class TempScope: @unchecked Sendable {
    private let lock = NSLock()
    private var folders: [URL] = []

    func newFolder() -> URL {
        let url = TempFiles.newFolder()
        lock.lock()
        folders.append(url)
        lock.unlock()
        return url
    }

    /// One folder the window no longer needs (a preview moved on).
    func remove(_ url: URL) {
        lock.lock()
        let held = folders.contains(url)
        folders.removeAll { $0 == url }
        lock.unlock()
        precondition(held, "\(url.path) is not one of this window's temporary folders")
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            NSLog("Oru: could not remove temporary folder %@: %@", url.path, error.localizedDescription)
        }
    }

    func removeAll() {
        lock.lock()
        let all = folders
        folders.removeAll()
        lock.unlock()
        for url in all {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                NSLog("Oru: could not remove temporary folder %@: %@", url.path, error.localizedDescription)
            }
        }
    }
}
