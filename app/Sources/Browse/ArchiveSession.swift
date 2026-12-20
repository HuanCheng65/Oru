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
        let title: String
        let handle: ArchiveHandle
        var info: ArchiveInfo
        var tree: Tree
        var password: String?
        var folder: String = ""
    }

    /// The workspace has Finder's four views; the mini window has list and
    /// icons, too narrow for columns, with Quick Look in place of a gallery.
    enum ViewMode: String, CaseIterable {
        // In Finder's order, which the workspace's toolbar follows.
        case icons, list, columns, gallery

        /// How the mini window shows this mode; the mode saved is kept.
        var inMiniWindow: ViewMode {
            switch self {
            case .list, .columns: .list
            case .icons, .gallery: .icons
            }
        }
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
    }

    enum Phase: Equatable {
        case loading
        case browsing
        /// `wrong`: the last password was rejected.
        case password(wrong: Bool)
        case extracting(Double)
        /// A file of unknown size would leave less than `Engine.spaceFloor`
        /// free; the extraction waits for an answer. `progress` is where it stopped.
        case lowSpace(free: UInt64, progress: Double)
        /// The extracted item's name already exists at the destination.
        case conflict(String)
        /// Files whose names are the same or differ only in case; the detail names them.
        case caseCollision(String)
        case problem(Problem)
    }

    struct Crumb: Hashable {
        let title: String
        let level: Int
        let folder: String
    }

    let archiveURL: URL
    @Published private(set) var levels: [Level] = [] {
        didSet { AppState.shared.refresh() }
    }
    @Published private(set) var phase: Phase = .loading {
        didSet { AppState.shared.refresh() }
    }

    /// The names can be re-read in another encoding: only while the list
    /// is shown. During an extraction the engine holds this archive, so a
    /// re-read would wait for it to finish, blocking the window.
    var canChangeEncoding: Bool {
        guard encoding != nil, case .browsing = phase else { return false }
        return true
    }
    @Published var selection: Set<String> = [] {
        didSet {
            if selection.isEmpty {
                cursor = nil
                anchor = nil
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
    @Published private(set) var viewMode: ViewMode = .list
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

    private enum Pending {
        /// `dest`: a folder the user chose (解压到…); nil for the usual place.
        case extract(indices: [UInt32]?, strip: String, renameCaseCollisions: Bool, dest: URL?)
        /// The archive hides its file names until a password is given.
        case openThenExtractAll
    }

    private var pending: Pending?
    private var sink: ProgressSink?
    private var placement: Placement.Pending?
    /// Set when the finished extraction should move the archive to the Trash.
    private var trashAfter = false
    /// Hidden folder of the extraction in progress or awaiting placement.
    private var activeStaging: URL?
    private let extractImmediately: Bool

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
        return query.isEmpty ? l.tree.items(in: l.folder) : l.tree.search(query)
    }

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
            for n in l.tree.items(in: folder) {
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
        viewMode.inMiniWindow == .list ? listRows.map(\.node) : items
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
        guard let root = levels.first else { return fileSize.map(Format.size) ?? "" }
        guard let total = root.info.totalSize else { return Format.files(root.tree.fileCount) }
        return Format.joined(Format.files(root.tree.fileCount), Format.size(total))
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
        let url = archiveURL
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
            let result = Result { try Engine.open(url, password: pw) }
            await MainActor.run {
                self.fingerprint = fp
                self.storedPassword = pw
                self.didOpen(result, title: url.lastPathComponent, url: url, password: pw)
            }
        }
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
            try PasswordStore.save(pw, for: fp, archiveName: displayName)
            storedPassword = pw
        } catch {
            pendingProblem = Problem(title: String(localized: "Can’t remember the password for \(Format.quoted(displayName))"), message: nil,
                                     detail: String(describing: error))
        }
    }

    private func didOpen(_ result: Result<(ArchiveHandle, ArchiveInfo), Error>, title: String, url: URL, password: String?) {
        switch result {
        case .success(let (handle, info)):
            let level = Level(url: url, title: title, handle: handle, info: info, tree: Tree(entries: info.entries), password: password)
            levels.append(level)
            selection = []
            // A typed password reaches opening only when the names needed
            // it, so opening proves it.
            if levels.count == 1 { rememberIfAsked(password) }
            if levels.count == 1 {
                if let saved = Preferences.viewMode(for: archiveURL), let m = ViewMode(rawValue: saved) {
                    viewMode = m
                } else {
                    viewMode = level.tree.isMostlyImages ? .icons : .list
                }
            }
            phase = .browsing
            if case .openThenExtractAll = pending {
                pending = nil
                extractAll()
            } else if levels.count == 1 && extractImmediately && info.encoding?.unsure != true {
                extractAll()
            }
        case .failure(let error as EngineError) where error.kind == .needPassword && levels.isEmpty:
            pending = .openThenExtractAll
            phase = .password(wrong: false)
        case .failure(let error as EngineError) where error.kind == .wrongPassword && levels.isEmpty:
            pending = .openThenExtractAll
            // A remembered password that no longer fits is not the user's mistake.
            let remembered = password != nil && password == storedPassword
            if remembered { forgetStored() }
            phase = .password(wrong: !remembered)
        case .failure(let error):
            phase = .problem(Self.problem(for: error, name: title, archive: self.archiveURL))
        }
    }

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

    /// Arrow keys: moves the cursor `step` rows (tiles) and selects it, or
    /// with `extend` selects everything from the anchor to it.
    func moveSelection(by step: Int, extend: Bool) {
        let list = visibleNodes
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
            levels.append(l)
        }
    }

    /// `from`: where the user was, for 返回; nil while travelling.
    private func enterNested(_ node: Node, from: Location?) {
        guard let l = current else { return }
        phase = .loading
        materialize([node], from: l) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let urls):
                let url = urls[0]
                Task.detached(priority: .userInitiated) {
                    let r = Result { try Engine.open(url, password: nil) }
                    await MainActor.run { self.didOpenNested(r, node: node, url: url, from: from) }
                }
            case .failure(let e):
                self.phase = .problem(Self.problem(for: e, name: node.name, archive: self.archiveURL))
            }
        }
    }

    private func didOpenNested(_ r: Result<(ArchiveHandle, ArchiveInfo), Error>, node: Node, url: URL, from: Location?) {
        switch r {
        case .success(let (h, info)):
            if let from { remember(from) }
            levels.append(Level(url: url, pathInParent: node.path, title: node.name, handle: h, info: info,
                                tree: Tree(entries: info.entries)))
            searchText = ""
            selection = []
            phase = .browsing
            if let target = heading {
                heading = nil
                travel(to: target)
            }
        case .failure(let e):
            heading = nil
            phase = .problem(Self.problem(for: e, name: node.name, archive: self.archiveURL))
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
        extract(indices: nil, strip: "", renameCaseCollisions: false, dest: nil)
    }

    /// `dest`: 解压到… a folder the user chose; nil for the usual place.
    func extractSelected(to dest: URL? = nil) {
        let nodes = selectedNodes
        guard let l = current, !nodes.isEmpty else { return }
        extract(indices: l.tree.indices(for: nodes), strip: Node.commonFolder(nodes), renameCaseCollisions: false, dest: dest)
    }

    /// The user chose to extract after all, numbering the later of each
    /// pair of names that differ only in case.
    func extractRenamingCaseCollisions() {
        guard case .caseCollision = phase, case .extract(let indices, let strip, _, let dest) = pending else { return }
        pending = nil
        extract(indices: indices, strip: strip, renameCaseCollisions: true, dest: dest)
    }

    private func needsPassword(_ indices: [UInt32]?) -> Bool {
        guard let l = current, l.password == nil, l.info.needsPassword else { return false }
        guard let indices else { return true }
        let set = Set(indices)
        return l.info.entries.contains { set.contains($0.index) && $0.encrypted }
    }

    private func extract(indices: [UInt32]?, strip: String, renameCaseCollisions: Bool, dest chosen: URL?) {
        guard let l = current else { return }
        // "移到废纸篓" applies only when the opened archive was fully extracted.
        let wholeArchive = indices == nil && levels.count == 1
        if needsPassword(indices) {
            pending = .extract(indices: indices, strip: strip, renameCaseCollisions: renameCaseCollisions, dest: chosen)
            phase = .password(wrong: false)
            return
        }
        let dest = chosen ?? Preferences.destination(for: archiveURL)
        let staging: URL
        do {
            staging = try Placement.makeStaging(in: dest, for: archiveURL)
        } catch {
            phase = .problem(Self.problem(for: error, name: displayName, archive: self.archiveURL))
            return
        }
        let req = ExtractRequest(indices: indices, dest: staging.path, stripPrefix: strip,
                                 password: l.password, quarantineFrom: archiveURL.path,
                                 renameCaseCollisions: renameCaseCollisions)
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
            let r = Result { try Engine.extract(handle, req, sink: sink) }
            // Clean up here, off the main thread: when the app is quitting the
            // main queue may not run this task's continuation.
            if case .failure = r { Placement.discard(staging) }
            sink.markFinished()
            await MainActor.run {
                self.didExtract(r, staging: staging, dest: dest, nameSource: nameSource,
                                retry: .extract(indices: indices, strip: strip, renameCaseCollisions: renameCaseCollisions, dest: chosen),
                                wholeArchive: wholeArchive)
            }
        }
    }

    private func didExtract(_ r: Result<Void, Error>, staging: URL, dest: URL, nameSource: URL,
                            retry: Pending, wholeArchive: Bool) {
        Notifier.shared.extractionEnded()
        thumbnails.release()
        trashAfter = wholeArchive && Preferences.afterExtract == .trash
        sink = nil
        switch r {
        case .success:
            // Extraction proves the password the data needed.
            if levels.count == 1 { rememberIfAsked(current?.password) }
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
                var remembered = false
                if var l = levels.popLast() {
                    // A remembered password that no longer fits is not the user's mistake.
                    remembered = levels.isEmpty && l.password != nil && l.password == storedPassword
                    l.password = nil
                    levels.append(l)
                }
                if remembered { forgetStored() }
                pending = retry
                phase = .password(wrong: ee.kind == .wrongPassword && !remembered)
            case .nameCollision:
                // Found before anything was written: ask, then retry renaming.
                pending = retry
                phase = .caseCollision(ee.detail ?? "")
            default:
                phase = .problem(Self.problem(for: ee, name: displayName, archive: self.archiveURL))
            }
        }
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

    private func finish(_ result: URL) {
        if let onExtracted {
            onExtracted(result)
        } else {
            Notifier.shared.extracted([result], title: String(localized: "Extracted \(Format.quoted(displayName))",
                                                              comment: "Notification title when an extraction finished while the user was in another app"))
        }
        if trashAfter {
            do {
                try FileManager.default.trashItem(at: archiveURL, resultingItemURL: nil)
            } catch {
                phase = .problem(Problem(title: String(localized: "Can’t move \(Format.quoted(displayName)) to the Trash"),
                                         message: nil, detail: error.localizedDescription))
                return
            }
            // The archive is gone: nothing is left to browse.
            close()
            return
        }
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
        if case .openThenExtractAll = pending {
            phase = .loading
            let url = archiveURL
            Task.detached(priority: .userInitiated) {
                let r = Result { try Engine.open(url, password: pw) }
                await MainActor.run { self.didOpen(r, title: url.lastPathComponent, url: url, password: pw) }
            }
            return
        }
        guard var l = levels.popLast() else { return }
        l.password = pw
        levels.append(l)
        let p = pending
        pending = nil
        if case .extract(let indices, let strip, let rename, let dest) = p {
            extract(indices: indices, strip: strip, renameCaseCollisions: rename, dest: dest)
        } else {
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
        case .extracting:
            sink?.cancel()
        case .lowSpace(_, let p):
            phase = .extracting(p)
            sink?.cancel()
        case .password:
            pending = nil
            if levels.isEmpty { close() } else { phase = .browsing }
        case .conflict:
            if let plan = placement { Placement.discard(plan.staging) }
            placement = nil
            activeStaging = nil
            phase = .browsing
        case .problem(let p):
            if levels.isEmpty || p.closesWindow { close() } else { phase = .browsing }
        case .caseCollision:
            pending = nil
            phase = .browsing
        case .loading, .browsing:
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
        thumbnails.stop()
        onClose?()
    }

    /// True while the engine is still writing.
    var isBusy: Bool { sink.map { !$0.isFinished } ?? false }

    /// At quit: remove a staging folder whose result was never placed.
    func abandonStaging() {
        if let s = activeStaging { Placement.discard(s) }
        activeStaging = nil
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
    func materialize(_ nodes: [Node], from level: Level? = nil, outlivesWindow: Bool = false,
                     sink: ProgressSink = ProgressSink { _ in },
                     completion: @escaping (Result<[URL], Error>) -> Void) -> URL? {
        guard let l = level ?? current else { return nil }
        let dir = outlivesWindow ? TempFiles.newFolder() : windowTemps.newFolder()
        // Search results may come from several folders.
        let strip = Node.commonFolder(nodes)
        let req = ExtractRequest(indices: l.tree.indices(for: nodes), dest: dir.path,
                                 stripPrefix: strip, password: l.password, quarantineFrom: archiveURL.path,
                                 renameCaseCollisions: false)
        let handle = l.handle
        thumbnails.hold()
        Task.detached(priority: .userInitiated) {
            let r = Result { try Engine.extract(handle, req, sink: sink) }
                .map { nodes.map { dir.appendingPathComponent($0.path(below: strip)) } }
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
    nonisolated static func materializeBlocking(handle: ArchiveHandle, indices: [UInt32], strip: String,
                                                password: String?, quarantineFrom: String, name: String,
                                                in dir: URL) throws -> URL {
        let req = ExtractRequest(indices: indices, dest: dir.path, stripPrefix: strip,
                                 password: password, quarantineFrom: quarantineFrom,
                                 renameCaseCollisions: false)
        try Engine.extract(handle, req, sink: ProgressSink { _ in })
        return dir.appendingPathComponent(name)
    }

    private func openWithDefaultApp(_ node: Node) {
        guard let l = current else { return }
        // An encrypted file opens only after the password is known; once it
        // is entered the window returns to the list (nothing is extracted).
        if needsPassword(l.tree.indices(for: [node])) {
            pending = nil
            phase = .password(wrong: false)
            return
        }
        materialize([node], outlivesWindow: true) { [weak self] r in
            switch r {
            case .success(let urls): NSWorkspace.shared.open(urls[0])
            case .failure(let e):
                guard let self else { return }
                self.phase = .problem(Self.problem(for: e, name: node.name, archive: self.archiveURL))
            }
        }
    }

    func show(_ problem: Problem) {
        phase = .problem(problem)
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
