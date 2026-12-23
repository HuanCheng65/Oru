import AppKit
import Combine
import SwiftUI

/// The 压缩… panel, and 存储为… of an archive, which offers the same
/// choices for what the archive holds.
@MainActor
final class CompressModel: ObservableObject {
    enum Phase: Equatable {
        case editing
        case compressing(Double)
        case conflict(String)
        /// 更新: these files are only in the archive, no longer among what
        /// is compressed.
        case onlyInArchive([String])
        /// Done, with a password made up here, which is to be passed on.
        case made([URL], password: String)
        case problem(ArchiveSession.Problem)
    }

    enum Page { case main, exclude, sensitive }

    let sources: [URL]
    /// 存储为…: the archive saved, which `sources` (its file) stands for.
    let archive: ArchiveSession?
    /// Where the archive goes: at first the folder of what is compressed or saved.
    @Published var folder: URL {
        didSet {
            // Beside the originals the plain name may be taken again.
            if let pasteboardFolder, oldValue == pasteboardFolder, folder != oldValue, name == baseName { name = offeredName }
        }
    }
    /// Where an archive for the pasteboard is made: it stays there for a
    /// day, long enough to be pasted.
    private var pasteboardFolder: URL?
    /// The archive goes on the pasteboard, not to a place chosen.
    var copies: Bool { folder == pasteboardFolder }
    let originalFolder: URL
    @Published var name: String
    /// The name to give, were it free, and the one offered.
    private let baseName: String
    private let offeredName: String
    @Published var password = ""
    /// Made up by 生成密码; shown, as no one has seen it, until changed.
    @Published private var generated: String?
    var passwordIsGenerated: Bool { generated != nil && generated == password }

    func generatePassword() {
        let new = PasswordMaker.make()
        generated = new
        password = new
    }
    @Published var options: CompressOptions {
        didSet {
            guard options != oldValue else { return }
            forgetPutBack(since: oldValue)
            if archive == nil, filter(options) != filter(oldValue) || options.keepMacMetadata != oldValue.keepMacMetadata { scan() }
        }
    }
    /// The preset chosen, which `options` may since differ from. None for
    /// 存储为… as it opens: it starts as the archive is.
    @Published private(set) var presetID: String?
    /// One archive for each of several items.
    @Published var separately = false
    @Published var testAfter = false {
        didSet { if !testAfter { trashOriginals = false } }
    }
    /// Only once the archive has proved good.
    @Published var trashOriginals = false {
        didSet { if trashOriginals { testAfter = true } }
    }
    @Published var showMore = false
    @Published var page: Page = .main
    @Published private(set) var phase: Phase = .editing

    /// What is there and what is left out; nil until read.
    @Published private(set) var scanned: ScanResult?
    /// The files cannot be read, or a name is not a valid pattern. Compressing
    /// reads the same files and reports the same failure.
    @Published private(set) var scanFailure: String?
    private var scanSink: ProgressSink?
    /// Items the rules leave out, put back by hand for this one time.
    @Published private(set) var putBack: [String: ExcludedItem] = [:]
    /// The files on the page of sensitive files, as it opened.
    @Published private(set) var sensitiveShown: [SensitiveFile] = []
    /// 压缩 was chosen before the scan was over: it goes on after it.
    private var submitsWhenScanned = false

    var onClose: (() -> Void)?
    /// Takes the archives made, for a shortcut; else they are shown in Finder.
    var onDone: (([URL]) -> Void)?
    /// Something for the user to decide came up with no panel shown.
    var onNeedsUser: (() -> Void)?
    private var sink: ProgressSink?
    /// A right-click 压缩 with the default preset: there is no panel to
    /// return to, so cancelling closes instead of going back to editing.
    var direct = false

    init(sources: [URL], preset chosen: CompressPreset? = nil, folder: URL? = nil) {
        self.sources = sources
        archive = nil
        let dir = sources[0].deletingLastPathComponent()
        self.folder = folder ?? dir
        originalFolder = dir
        let preset = chosen ?? PresetStore.shared.defaultPreset
        presetID = preset.id
        options = preset.options
        initial = preset.options
        let base = sources.count == 1 ? Self.baseName(of: sources[0]) : dir.lastPathComponent
        baseName = base
        offeredName = Self.freeName(base, ext: preset.options.format.rawValue, in: folder ?? dir)
        name = offeredName
        scan()
    }

    /// 存储为… of `archive`: its own format, when this app can write it, and
    /// how it is encrypted, chosen at first, so that saving unchanged keeps
    /// what it holds as stored.
    init(archive: ArchiveSession) {
        guard let root = archive.levels.first else { preconditionFailure("存储为… with no archive read") }
        self.archive = archive
        sources = [archive.archiveURL]
        let dir = archive.archiveURL.deletingLastPathComponent()
        folder = dir
        originalFolder = dir
        let format = CompressRequest.Format(rawValue: root.info.format) ?? .zip
        var o = CompressOptions(format: format, level: format == .sevenZ ? .small : .normal,
                                keepMacMetadata: format == .sevenZ, windowsNames: format == .zip)
        let set = archive.protection
        o.usePassword = archive.hasPassword
        o.encryption = (set?.encryption ?? root.info.zipEncryption.map { $0 == .aes256 ? .aes256 : .standard }) ?? .standard
        o.encryptNames = set?.encryptNames ?? root.info.namesEncrypted
        options = o
        initial = o
        baseName = Placement.baseName(of: archive.archiveURL)
        offeredName = Self.freeName(baseName, ext: o.format.rawValue, in: dir)
        name = offeredName
    }

    private static func baseName(of url: URL) -> String {
        url.hasDirectoryPath ? url.lastPathComponent : url.deletingPathExtension().lastPathComponent
    }

    /// `base`, or Finder's "base 2"… if `base.ext` is taken in `folder`.
    private static func freeName(_ base: String, ext: String, in folder: URL) -> String {
        let first = folder.appendingPathComponent(base + "." + ext)
        guard Placement.exists(first) else { return base }
        return String(Placement.uniqueTarget(first).lastPathComponent.dropLast(ext.count + 1))
    }

    /// The options as the panel opened with them.
    private let initial: CompressOptions

    /// 存储为… left as it opened, in the archive's own format: what the
    /// archive holds is carried over as stored, nothing compressed anew.
    var keepsData: Bool {
        guard let archive, let own = archive.ownFormat else { return false }
        return options.format == own && options.effective == initial.effective && password.isEmpty
    }

    /// 存储为… of an archive with a password: left empty, the field keeps it.
    var keepsPassword: Bool { archive?.hasPassword == true }

    // MARK: Presets

    var preset: CompressPreset? { presetID.flatMap(PresetStore.shared.preset) }

    /// The options are no longer the chosen preset's, or for 存储为… with
    /// none chosen, the archive's own.
    var isModified: Bool { (preset?.options ?? initial).effective != options.effective }

    func restore() { options = preset?.options ?? initial }

    func choose(_ preset: CompressPreset) {
        presetID = preset.id
        options = preset.options
    }

    func saveAsPreset(name: String, symbol: String) {
        presetID = PresetStore.shared.add(name: name, symbol: symbol, options: options.effective).id
    }

    func updatePreset() {
        guard let presetID else { preconditionFailure("no preset to update") }
        PresetStore.shared.change(presetID) { $0.options = options.effective }
        objectWillChange.send()
    }

    // MARK: Location

    private static let recentKey = "recentCompressFolders"

    /// The usual folders, without the one things are compressed in.
    var usualFolders: [URL] {
        [FileManager.SearchPathDirectory.desktopDirectory, .documentDirectory, .downloadsDirectory]
            .compactMap { FileManager.default.urls(for: $0, in: .userDomainMask).first?.standardizedFileURL }
            .filter { !Self.same($0, originalFolder) }
    }

    /// Folders chosen with 其他… before that are still there.
    var recentFolders: [URL] {
        (UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? [])
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            .filter { url in !Self.same(url, originalFolder) && !usualFolders.contains { Self.same($0, url) } && Placement.exists(url) }
    }

    static func same(_ a: URL, _ b: URL) -> Bool { a.standardizedFileURL.path == b.standardizedFileURL.path }

    func copyToPasteboard() {
        let temporary = pasteboardFolder ?? TempFiles.newFolder()
        pasteboardFolder = temporary
        folder = temporary
        if name == offeredName { name = baseName }
        // The only copy left would be a temporary one.
        trashOriginals = false
    }

    /// 其他…: any folder, chosen in the system's panel.
    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = String(localized: "Choose")
        panel.begin { [weak self] response in
            guard let self else { return }
            guard response == .OK, let url = panel.url?.standardizedFileURL else {
                // The menu shows 其他… as chosen until told again.
                self.objectWillChange.send()
                return
            }
            var recent = UserDefaults.standard.stringArray(forKey: Self.recentKey) ?? []
            recent.removeAll { $0 == url.path }
            recent.insert(url.path, at: 0)
            UserDefaults.standard.set(Array(recent.prefix(5)), forKey: Self.recentKey)
            self.folder = url
        }
    }

    // MARK: Leaving out files

    private func filter(_ o: CompressOptions) -> CompressRequest.Filter {
        CompressRequest.Filter(gitIgnored: o.excludeGitIgnored, versionControl: o.excludeVersionControl,
                               sensitive: o.sensitiveFiles == .exclude, names: o.excludedNames, keep: putBack.keys.sorted())
    }

    /// A rule turned off, or a name removed, has nothing left to put back.
    private func forgetPutBack(since old: CompressOptions) {
        let kept = putBack.filter { _, item in
            switch item.by {
            case .git: options.excludeGitIgnored
            case .versionControl: options.excludeVersionControl
            case .sensitive: options.sensitiveFiles == .exclude
            case .name: options.excludedNames == old.excludedNames
            }
        }
        if kept.count != putBack.count { putBack = kept }
    }

    private func scan() {
        scanSink?.cancel()
        let sink = ProgressSink { _ in }
        scanSink = sink
        let request = ScanRequest(sources: sources.map(\.path), filter: filter(options), keepMacMetadata: options.keepMacMetadata)
        Task.detached(priority: .userInitiated) {
            let r = Result { try Engine.scan(request, sink: sink) }
            await MainActor.run { self.didScan(r, by: sink) }
        }
    }

    private func didScan(_ r: Result<ScanResult, Error>, by sink: ProgressSink) {
        // Another has begun, or the window is gone.
        guard scanSink === sink, !sink.isCancelled else { return }
        scanSink = nil
        switch r {
        case .success(let result):
            scanned = result
            scanFailure = nil
        case .failure(let e):
            scanned = nil
            scanFailure = (e as? EngineError)?.detail ?? String(describing: e)
        }
        if submitsWhenScanned {
            submitsWhenScanned = false
            // Shown for the first time only now.
            if !reminders.isEmpty || leavesNothing {
                phase = .editing
                onNeedsUser?()
            } else {
                submit()
            }
        }
    }

    /// Sensitive files the user is reminded of.
    var reminders: [SensitiveFile] {
        options.sensitiveFiles == .remind ? scanned?.sensitive ?? [] : []
    }

    var leavesNothing: Bool { scanned.map { $0.files == 0 && !$0.excluded.isEmpty } ?? false }

    /// What the rules leave out, with what was put back, the largest first.
    var leftOut: [ExcludedItem] {
        ((scanned?.excluded ?? []).filter { putBack[$0.path] == nil } + putBack.values)
            .sorted { ($0.size, $1.path) > ($1.size, $0.path) }
    }

    func size(leftOutBy rule: ExcludedItem.Rule) -> UInt64 {
        (scanned?.excluded ?? []).filter { $0.by == rule }.reduce(0) { $0 + $1.size }
    }

    func setPutBack(_ item: ExcludedItem, _ on: Bool) {
        putBack[item.path] = on ? item : nil
        scan()
    }

    func showSensitive() {
        sensitiveShown = reminders
        page = .sensitive
    }

    func isCompressed(_ file: SensitiveFile) -> Bool {
        options.sensitiveFiles != .exclude || putBack[file.path] != nil
    }

    /// Leaving out one of them leaves out sensitive files, the others put back.
    func setCompressed(_ file: SensitiveFile, _ on: Bool) {
        let chosen = sensitiveShown.filter { $0.path == file.path ? on : isCompressed($0) }
        for f in sensitiveShown { putBack[f.path] = nil }
        if chosen.count == sensitiveShown.count {
            options.sensitiveFiles = .remind
        } else {
            options.sensitiveFiles = .exclude
            for f in chosen { putBack[f.path] = ExcludedItem(path: f.path, isDir: false, size: f.size, by: .sensitive) }
            scan()
        }
    }

    /// Names worth leaving out that are there and not yet left out.
    var suggestedNames: [String] {
        (scanned?.generated ?? []).filter { !options.excludedNames.contains($0) }
    }

    /// `path` from the folder compressed, or with several from its own.
    func shownPath(_ path: String) -> String {
        for s in sources where path.hasPrefix(s.path + "/") {
            let root = sources.count == 1 ? s.path : s.deletingLastPathComponent().path
            return String(path.dropFirst(root.count + 1))
        }
        return path
    }

    // MARK: Header

    var title: String {
        if let archive { return String(localized: "Save \(Format.quoted(archive.displayName)) As") }
        return copies ? String(localized: "Compress and Copy \(Format.items(sources.count))") : String(localized: "Compress \(Format.items(sources.count))")
    }

    var subtitle: String {
        if let archive { return archive.countText }
        let names = sources.prefix(3).map(\.lastPathComponent)
            .joined(separator: String(localized: ", ", comment: "Between file names in a list"))
        return names + (sources.count > 3 ? String(localized: " and more", comment: "After the first three names when more are being compressed") : "")
    }

    var sizeText: String {
        if let archive { return archive.totalSize.map(Format.size) ?? "" }
        return scanned.map { Format.size($0.size) } ?? ""
    }

    // MARK: Compressing

    /// One archive to write.
    private struct Job {
        var sources: [URL]
        var target: URL
    }

    private var jobs: [Job] {
        let ext = "." + options.format.rawValue
        guard separately else {
            return [Job(sources: sources, target: folder.appendingPathComponent(name.trimmingCharacters(in: .whitespaces) + ext))]
        }
        // "报告.pdf" and "报告.docx" side by side cannot both be "报告.zip".
        var used = Set<String>()
        return sources.map { s in
            let base = Self.baseName(of: s)
            var name = base
            var n = 2
            while !used.insert(name.lowercased()).inserted {
                name = "\(base) \(n)"
                n += 1
            }
            return Job(sources: [s], target: folder.appendingPathComponent(name + ext))
        }
    }

    /// The archive needs a password.
    var needsPassword: Bool { options.effective.usePassword }

    var canSubmit: Bool {
        (separately || !name.trimmingCharacters(in: .whitespaces).isEmpty && !name.contains("/"))
            && (!needsPassword || !password.isEmpty || keepsPassword) && (!options.split || options.volumeSize > 0) && !leavesNothing
    }

    /// The archive's names already in use: itself, or with volumes its first one.
    private func taken(_ url: URL) -> Bool {
        Placement.exists(url) || (options.split && Placement.exists(Self.volume(url, 1)))
    }

    nonisolated private static func volume(_ url: URL, _ n: Int) -> URL {
        url.appendingPathExtension(String(format: "%03d", n))
    }

    func submit() {
        guard canSubmit else { return }
        if let scanSink {
            submitsWhenScanned = true
            sink = scanSink
            phase = .compressing(0)
            return
        }
        let jobs = self.jobs
        if let first = jobs.first(where: { taken($0.target) }) {
            phase = .conflict(first.target.lastPathComponent)
            return
        }
        run(jobs)
    }

    /// The archive saved itself, or another part of it when it is split:
    /// written over in one step once the new one is complete, never moved
    /// to the Trash first, as it is still to be read.
    private func isArchiveSaved(_ url: URL) -> Bool {
        guard let archive, let root = archive.levels.first else { return false }
        let own = archive.archiveURL.standardizedFileURL
        let url = url.standardizedFileURL
        if url == own { return true }
        let part = { (u: URL) in u.pathExtension.count == 3 && u.pathExtension.allSatisfy(\.isNumber) }
        return root.info.volumes > 1 && part(own) && part(url) && url.deletingPathExtension() == own.deletingPathExtension()
    }

    func resolveConflict(_ r: Placement.Resolution) {
        var jobs = self.jobs
        let split = options.split
        switch r {
        case .keepBoth:
            for i in jobs.indices where taken(jobs[i].target) {
                let others = jobs.map(\.target)
                jobs[i].target = Placement.uniqueTarget(jobs[i].target) { candidate in
                    others.contains { Self.same($0, candidate) } || (split && Placement.exists(Self.volume(candidate, 1)))
                }
            }
        case .replace:
            do {
                for job in jobs {
                    // The archive, and every volume of an old split one.
                    var old = [job.target]
                    if split {
                        var n = 1
                        while Placement.exists(Self.volume(job.target, n)) {
                            old.append(Self.volume(job.target, n))
                            n += 1
                        }
                    }
                    for url in old where Placement.exists(url) && !isArchiveSaved(url) {
                        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    }
                }
            } catch {
                phase = .problem(.init(title: String(localized: "Can’t compress"), message: nil, detail: error.localizedDescription))
                return
            }
        }
        run(jobs)
    }

    // MARK: Updating

    /// An archive there already that was made of these items.
    struct Old: Equatable {
        let url: URL
        let encrypted: Bool
    }

    @Published private(set) var old: Old?

    /// Where such an archive would be: at the name taken, or while the name
    /// is still the one offered, at the plain name it steps aside for.
    var oldPlace: URL? {
        guard archive == nil, !copies, !separately, [.zip, .sevenZ].contains(options.format) else { return nil }
        switch phase {
        case .conflict: return jobs[0].target
        case .editing where name == offeredName || name == baseName:
            return folder.appendingPathComponent(baseName + "." + options.format.rawValue)
        case .editing: return nil
        default: return old?.url
        }
    }

    /// Looks for it, whenever `oldPlace` changes.
    func lookForOld() async {
        let place = oldPlace
        if old?.url == place { return }
        old = nil
        guard let place, Placement.exists(place) else { return }
        let r = await Task.detached(priority: .userInitiated) { Result { try Engine.open(place, password: nil).1 } }.value
        guard place == oldPlace else { return }
        switch r {
        case .success(let info):
            if info.editable, info.volumes == 1, ArchiveUpdate.isOf(sources, info) {
                old = Old(url: place, encrypted: info.needsPassword)
            }
        case .failure(let e):
            // Damaged, or its names are encrypted: there is only no 更新 to
            // offer, and nothing the user asked for has failed.
            NSLog("Oru: %@ is not offered to be updated: %@", place.path, String(describing: e))
        }
    }

    /// The options say how a new archive is written. An update writes into
    /// the old one as that is, so they must not ask for anything else.
    var canUpdate: Bool {
        guard let old, scanned != nil, !leavesNothing else { return false }
        let o = options.effective
        return old.encrypted == o.usePassword && (!o.usePassword || !password.isEmpty)
            && o.volumeBytes == nil && !o.keepMacMetadata && o.windowsNames
    }

    /// Worked out, and waiting to know about the files only in the archive.
    private var pendingUpdate: ArchiveUpdate?

    /// 更新: writes what is new or changed into the archive made before.
    func update() {
        guard canUpdate, let url = old?.url else { return }
        let request = ScanRequest(sources: sources.map(\.path), filter: filter(options.effective), keepMacMetadata: false)
        let sink = ProgressSink { _ in }
        self.sink = sink
        phase = .compressing(0)
        Task.detached(priority: .userInitiated) {
            let r = Result {
                let listed = try Engine.list(request, sink: sink)
                let (handle, info) = try Engine.open(url, password: nil)
                return ArchiveUpdate(handle, info, with: listed)
            }
            await MainActor.run {
                switch r {
                case .success(let update) where update.gone.isEmpty:
                    self.write(update, to: url, removingGone: true)
                case .success(let update):
                    self.sink = nil
                    self.pendingUpdate = update
                    self.phase = .onlyInArchive(update.gone)
                case .failure(let e):
                    self.done(.failure(e), trash: false, sources: [])
                }
            }
        }
    }

    func resolveOnlyInArchive(remove: Bool) {
        guard case .onlyInArchive = phase, let update = pendingUpdate, let url = old?.url else { return }
        pendingUpdate = nil
        write(update, to: url, removingGone: remove)
    }

    private func write(_ update: ArchiveUpdate, to url: URL, removingGone: Bool) {
        let password = options.effective.usePassword ? self.password : nil
        let test = testAfter
        let trash = trashOriginals
        let sources = self.sources
        guard let request = update.request(removingGone: removingGone, password: password) else {
            done(.success([url]), trash: trash, sources: sources)
            return
        }
        let testing = Counter()
        let writing = test ? 0.7 : 1
        let sink = ProgressSink { [weak self] p in
            let overall = testing.value.1 ? writing + p * (1 - writing) : p * writing
            Task { @MainActor in
                guard let self, case .compressing = self.phase else { return }
                self.phase = .compressing(overall)
            }
        }
        self.sink = sink
        phase = .compressing(0)
        Task.detached(priority: .userInitiated) {
            let r = Result { () throws -> [URL] in
                let written: URL
                do {
                    written = URL(fileURLWithPath: try Engine.update(update.handle, request, sink: sink).output)
                } catch let e as EngineError where e.kind == .serviceLost {
                    // The engine could not clean up after itself.
                    for failure in ArchiveSession.removeLeftovers(beside: url) { NSLog("Oru: %@", failure) }
                    throw e
                }
                do {
                    if test {
                        testing.value = (0, true)
                        let (handle, _) = try Engine.open(written, password: password)
                        guard try Engine.test(handle, password: password, sink: sink).isGood else {
                            throw Damaged(name: url.lastPathComponent)
                        }
                    }
                    // As with 替换, the old one can be had back.
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    try FileManager.default.moveItem(at: written, to: url)
                } catch {
                    if Placement.exists(written) { Self.removeStaging(written) }
                    throw error
                }
                return [url]
            }
            await MainActor.run { self.done(r, trash: trash, sources: sources) }
        }
    }

    /// Hands 存储为… to the window, which writes it as edits are saved.
    var onSaveAs: ((ArchiveSession.SaveAsPlan) -> Void)?

    /// The archive written does not read back as it should.
    private struct Damaged: Error { let name: String }

    private func run(_ jobs: [Job]) {
        let o = options.effective
        if let archive {
            let out = jobs[0].target
            let password: ArchiveSession.SaveAsPlan.Password = !o.usePassword ? .none : password.isEmpty ? .current : .new(password)
            onSaveAs?(ArchiveSession.SaveAsPlan(
                target: isArchiveSaved(out) ? archive.archiveURL : out, format: o.format, level: o.level, password: password,
                encryption: o.encryption, encryptNames: o.encryptNames, volumeSize: o.volumeBytes,
                keepMacMetadata: o.keepMacMetadata, windowsNames: o.windowsNames, keepsData: keepsData))
            return
        }
        let requests = jobs.map { job in
            CompressRequest(
                sources: job.sources.map(\.path), output: job.target.path, format: o.format,
                password: o.usePassword ? password : nil,
                // ZIP chooses how to encrypt; 7z always uses AES-256.
                encryption: o.usePassword && o.format == .zip ? o.encryption : nil,
                encryptNames: o.encryptNames, volumeSize: o.volumeBytes, level: o.level,
                keepMacMetadata: o.keepMacMetadata, windowsNames: o.windowsNames, filter: filter(o), comment: nil)
        }
        let test = testAfter
        let count = Double(jobs.count)
        // What each archive's writing takes of its share; testing has the rest.
        let writing = test ? 0.7 : 1
        let done = Counter()
        let sink = ProgressSink { [weak self] p in
            let (n, testing) = done.value
            let overall = (Double(n) + (testing ? writing + p * (1 - writing) : p * writing)) / count
            Task { @MainActor in
                guard let self, case .compressing = self.phase else { return }
                self.phase = .compressing(overall)
            }
        }
        self.sink = sink
        phase = .compressing(0)
        let trash = trashOriginals
        let sources = self.sources
        Task.detached(priority: .userInitiated) {
            let r = Result { () throws -> [URL] in
                var placed: [URL] = []
                for (n, request) in requests.enumerated() {
                    done.value = (n, false)
                    placed += try Self.make(request, sink: sink, test: test) { done.value = (n, true) }
                }
                return placed
            }
            await MainActor.run { self.done(r, trash: trash, sources: sources) }
        }
    }

    /// Which archive is being written, and whether it is being tested:
    /// set by the worker, read as progress arrives from the service.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = (0, false)
        var value: (Int, Bool) {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    /// Writes one archive in a hidden folder, tests it there when asked,
    /// and moves it into place.
    nonisolated private static func make(_ request: CompressRequest, sink: ProgressSink, test: Bool, onTest: () -> Void) throws -> [URL] {
        let target = URL(fileURLWithPath: request.output)
        let staging = try Placement.makeCompressStaging(for: target)
        // Whatever happens, the staging folder goes; on success what was
        // written (the archive, or each of its volumes) is moved out first.
        defer { removeStaging(staging) }
        var request = request
        request.output = staging.appendingPathComponent(target.lastPathComponent).path
        let outputs = try Engine.compress(request, sink: sink).outputs.map { URL(fileURLWithPath: $0) }
        if test {
            onTest()
            let (handle, _) = try Engine.open(outputs[0], password: request.password)
            guard try Engine.test(handle, password: request.password, sink: sink).isGood else {
                throw Damaged(name: target.lastPathComponent)
            }
        }
        return try outputs.map { written in
            let placed = target.deletingLastPathComponent().appendingPathComponent(written.lastPathComponent)
            try FileManager.default.moveItem(at: written, to: placed)
            return placed
        }
    }

    nonisolated private static func removeStaging(_ staging: URL) {
        do {
            try FileManager.default.removeItem(at: staging)
        } catch {
            NSLog("Oru: could not remove compress staging folder %@: %@", staging.path, error.localizedDescription)
        }
    }

    private func done(_ r: Result<[URL], Error>, trash: Bool, sources: [URL]) {
        sink = nil
        switch r {
        case .success(let placed):
            if trash {
                do {
                    for s in sources { try FileManager.default.trashItem(at: s, resultingItemURL: nil) }
                } catch {
                    phase = .problem(.init(title: String(localized: "Can’t move the originals to the Trash"), message: nil, detail: error.localizedDescription))
                    return
                }
            }
            if passwordIsGenerated, options.effective.usePassword {
                // Copied at once, to be pasted before the password is.
                if copies { hand(placed) }
                phase = .made(placed, password: password)
                return
            }
            hand(placed)
            onClose?()
        case .failure(let e as EngineError) where e.kind == .cancelled:
            if direct { onClose?() } else { phase = .editing }
        case .failure(let e as Damaged):
            phase = .problem(.init(title: String(localized: "\(Format.quoted(e.name)) is damaged"),
                                   message: String(localized: "It didn’t pass the test and was not kept. The original files are unchanged."), detail: nil))
        case .failure(let e):
            phase = .problem(Self.problem(for: e))
        }
    }

    private func hand(_ placed: [URL]) {
        if let onDone {
            onDone(placed)
        } else if copies {
            Clipboard.copyFiles(placed)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(placed)
        }
    }

    static func problem(for error: Error) -> ArchiveSession.Problem {
        guard let e = error as? EngineError else {
            return .init(title: String(localized: "Can’t compress"), message: nil, detail: String(describing: error))
        }
        let detail = [e.kind.rawValue, e.detail].compactMap { $0 }.joined(separator: ": ")
        switch e.kind {
        case .nameCollision:
            return .init(title: String(localized: "Can’t compress"), message: String(localized: "Two files would have the same name after being renamed to work on Windows."), detail: detail)
        case .diskFull:
            return .init(title: String(localized: "Can’t compress"), message: String(localized: "There isn’t enough disk space."), detail: detail)
        case .wrongPassword, .needPassword:
            return .init(title: String(localized: "Can’t compress"), message: String(localized: "The password isn’t the archive’s."), detail: detail)
        case .serviceLost:
            // The engine service ended mid-call; a fresh one starts on retry.
            return .init(title: String(localized: "Can’t compress"), message: String(localized: "Something went wrong while compressing. You can try again."), detail: detail)
        default:
            return .init(title: String(localized: "Can’t compress"), message: nil, detail: detail)
        }
    }

    func cancel() {
        switch phase {
        case .compressing:
            if submitsWhenScanned {
                submitsWhenScanned = false
                if direct { onClose?() } else { phase = .editing }
            } else {
                sink?.cancel()
            }
        case .made(let placed, _):
            if !copies { hand(placed) }
            onClose?()
        case .onlyInArchive:
            pendingUpdate = nil
            phase = .editing
        case .conflict, .problem:
            if direct { onClose?() } else { phase = .editing }
        case .editing:
            if page == .main { onClose?() } else { page = .main }
        }
    }

    /// The window is gone: nothing waits for the scan.
    func windowClosed() { scanSink?.cancel() }
}
