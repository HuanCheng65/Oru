import AppKit
import Combine

/// Several archives extracted from one right-click (prototype
/// BatchRunning/BatchDone): one at a time, each opened only when its turn
/// comes, so a lost engine service takes no waiting archive with it.
///
/// An archive that needs the user (a password, a name already taken,
/// names that may be garbled) is set aside and the queue goes on; at the
/// end the window lists those, each handed to an ordinary mini window on
/// request. A nearly full disk is the exception: the engine is waiting on
/// it mid-write, so the whole queue pauses and asks.
@MainActor
final class BatchQueue: ObservableObject {
    enum State: Equatable {
        case waiting
        case running(Double)
        case extracted
        /// Needs the user; its session is kept, ready for a mini window.
        case held(Hold)
        /// Could not be extracted, or not all of it; the message says why.
        case failed(String)
    }

    enum Hold: Equatable {
        case password
        case taken(String)
        case caseCollision
        case encoding
        case license
    }

    struct Item: Identifiable {
        let id = UUID()
        let url: URL
        var state: State = .waiting
        var name: String { url.lastPathComponent }
    }

    @Published private(set) var items: [Item] = []
    /// The running archive's write would leave this little free space.
    @Published private(set) var lowSpace: UInt64?
    /// Stopped by the user, or ran out of archives.
    @Published private(set) var isFinished = false

    /// The archive running now, and those set aside: sessions the queue owns.
    private(set) var sessions: [UUID: ArchiveSession] = [:]
    private var watching: AnyCancellable?
    private var results: [URL] = []
    /// Which archive of this queue made each item placed, by its path.
    private var made: [String: URL] = [:]
    private var stopping = false
    private var dismissed = false

    /// Called once nothing is running or waiting.
    var onFinished: (() -> Void)?
    /// A held archive is handed to a mini window.
    var onHandOver: ((ArchiveSession) -> Void)?

    // MARK: Queue

    /// Appends archives not already queued; starts if idle.
    func add(_ urls: [URL]) {
        let queued = Set(items.map { $0.url.standardizedFileURL })
        for url in urls where !queued.contains(url.standardizedFileURL) {
            items.append(Item(url: url))
        }
        isFinished = false
        if current == nil { startNext() }
    }

    func remove(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].state == .waiting else { return }
        items.remove(at: i)
    }

    var position: Int { (items.firstIndex { $0.id == current } ?? items.count - 1) + 1 }
    var held: [Item] { items.filter { if case .held = $0.state { return true }; if case .failed = $0.state { return true }; return false } }
    var extractedCount: Int { items.filter { $0.state == .extracted }.count }

    private var current: UUID? {
        items.first { if case .running = $0.state { return true }; return false }?.id
    }

    private func startNext() {
        // A question belonged to the archive that just left the queue.
        lowSpace = nil
        guard !stopping, let i = items.firstIndex(where: { $0.state == .waiting }) else {
            finish()
            return
        }
        let id = items[i].id
        items[i].state = .running(0)
        let session = ArchiveSession(url: items[i].url, extractImmediately: true)
        let url = items[i].url
        session.onExtracted = { [weak self] result in
            self?.results.append(result)
            self?.made[result.standardizedFileURL.path] = url
        }
        session.onClose = { [weak self] in self?.closed(id) }
        sessions[id] = session
        watching = session.$phase.sink { [weak self] phase in
            // @Published reports before the value is set: read it on the next turn.
            DispatchQueue.main.async { self?.observe(id, phase) }
        }
        session.load()
    }

    private func observe(_ id: UUID, _ phase: ArchiveSession.Phase) {
        guard current == id, let session = sessions[id] else { return }
        switch phase {
        case .loading:
            break
        case .extracting(let p):
            lowSpace = nil
            set(id, .running(p))
        case .lowSpace(let free, _):
            lowSpace = free
        case .browsing:
            // Opened but not extracting: the names may be garbled, which
            // only the user can judge (a cancel also lands here, see stop()).
            if session.encoding?.unsure == true { hold(id, .encoding) }
        case .password:
            hold(id, .password)
        case .conflict(let name):
            // The next part of what was just extracted joins it. A folder
            // that was there before is the user's to decide about.
            if session.canMerge, let target = session.conflictTarget?.standardizedFileURL.path,
               let first = made[target], Self.areParts(first, session.archiveURL) {
                session.mergeIntoExisting()
            } else {
                hold(id, .taken(name))
            }
        case .merging:
            break
        case .mergeClash:
            // Parts of one download share no file with other contents.
            guard let target = session.conflictTarget else { preconditionFailure("a merge with nothing to place") }
            hold(id, .taken(target.lastPathComponent))
        case .caseCollision:
            hold(id, .caseCollision)
        case .problem(let p):
            set(id, .failed(p.message ?? p.title))
            end(id)
        case .extractedPartly(let damaged, _):
            set(id, .failed(ArchiveSession.leftOutText(damaged.count)))
            end(id)
        case .license:
            hold(id, .license)
        case .saving, .testing, .tested, .installing, .appRunning, .installDenied, .installed, .installedFonts, .choosingFonts, .salvaging, .salvaged, .ejectBusy:
            preconditionFailure("a batch only extracts: \(phase)")
        }
    }

    /// Two archives named as parts of one download are, by Google Drive
    /// and the like: the same but for one number ("照片-001", "照片-002").
    /// Longer numbers are dates and years, which tell versions apart.
    static func areParts(_ a: URL, _ b: URL) -> Bool {
        let pieces = { (u: URL) in
            Placement.baseName(of: u).lowercased().split(omittingEmptySubsequences: false) { !$0.isASCII || !$0.isNumber }
        }
        let text = { (u: URL) in Placement.baseName(of: u).lowercased().filter { !$0.isASCII || !$0.isNumber } }
        let (x, y) = (pieces(a), pieces(b))
        guard text(a) == text(b), x.count == y.count else { return false }
        let differing = zip(x, y).filter { $0 != $1 }
        return differing.count == 1 && (1...3).contains(differing[0].0.count) && (1...3).contains(differing[0].1.count)
    }

    private func hold(_ id: UUID, _ why: Hold) {
        watching = nil
        set(id, .held(why))
        startNext()
    }

    /// The session closed itself: placed and done, or cancelled.
    private func closed(_ id: UUID) {
        guard sessions[id] != nil else { return }
        sessions[id] = nil
        if current == id {
            watching = nil
            set(id, stopping ? .waiting : .extracted)
            if stopping { items.removeAll { $0.id == id } }
            startNext()
        }
    }

    /// A failed archive's session is done with.
    private func end(_ id: UUID) {
        watching = nil
        let s = sessions.removeValue(forKey: id)
        s?.onClose = nil
        s?.close()
        startNext()
    }

    private func set(_ id: UUID, _ state: State) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].state = state
    }

    // MARK: User

    func continueDespiteLowSpace() {
        guard let id = current, let s = sessions[id] else { return }
        lowSpace = nil
        s.continueDespiteLowSpace()
    }

    /// 停止: the running archive is cancelled (its partial output removed)
    /// and those waiting are dropped; those set aside stay listed.
    func stop() {
        stopping = true
        lowSpace = nil
        items.removeAll { $0.state == .waiting }
        if let id = current, let s = sessions[id] {
            // Cancel lands as .browsing; close() then ends the session.
            watching = nil
            s.onClose = nil
            s.close()
            sessions[id] = nil
            items.removeAll { $0.id == id }
        }
        finish()
    }

    /// 输入密码… / 解压… / 打开…: the archive leaves the queue for a mini window.
    func handOver(_ id: UUID) {
        guard let s = sessions.removeValue(forKey: id) else { return }
        s.onExtracted = nil
        s.onClose = nil
        items.removeAll { $0.id == id }
        onHandOver?(s)
        if held.isEmpty { onFinished?() }
    }

    /// 好, or the window closed: what is left is given up. A session set
    /// aside after extracting (a name already taken) discards its output.
    func dismiss() {
        guard !dismissed else { return }
        dismissed = true
        for (_, s) in sessions {
            s.onClose = nil
            s.close()
        }
        sessions = [:]
        items = []
        onFinished?()
    }

    private func finish() {
        guard current == nil else { return }
        isFinished = true
        let done = results
        results = []
        if !done.isEmpty {
            Notifier.shared.extracted(done, title: done.count == 1
                ? String(localized: "Extracted \(Format.quoted(items.first { $0.state == .extracted }?.name ?? done[0].lastPathComponent))",
                         comment: "Notification title when an extraction finished while the user was in another app")
                : String(localized: "\(done.count) archives extracted"))
        }
        if held.isEmpty {
            onFinished?()
        } else {
            Notifier.shared.batchNeedsAttention(held.count, extracted: extractedCount)
        }
    }

    /// Sessions that may still be writing, for the app's quit.
    var allSessions: [ArchiveSession] { Array(sessions.values) }
}
