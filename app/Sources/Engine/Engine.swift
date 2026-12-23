import Foundation

// The app's side of the engine. Calls go to the engine service
// (ArcEngine.xpc, see Shared/EngineProtocol.swift) and decode its
// {"ok": …} / {"err": …} envelope; errors surface as `EngineError`.

/// Receives progress from the engine service and carries a cancel back to it.
final class ProgressSink: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var finished = false
    /// Sends the cancel to the service once the operation has started there.
    private var sendCancel: (() -> Void)?
    private var sendProceed: (() -> Void)?
    private let onProgress: @Sendable (Double) -> Void
    /// Asked, with the free bytes, when an extraction would leave less than
    /// `Engine.spaceFloor` free; answer with `proceedDespiteLowSpace` or
    /// `cancel`. Without it the extraction stops there with disk_full: for
    /// extractions with no window to ask in.
    fileprivate let onLowSpace: (@Sendable (UInt64) -> Void)?

    init(onProgress: @escaping @Sendable (Double) -> Void, onLowSpace: (@Sendable (UInt64) -> Void)? = nil) {
        self.onProgress = onProgress
        self.onLowSpace = onLowSpace
    }

    /// The answer to `onLowSpace`: go on writing. The operation may have
    /// ended meanwhile (the service was lost); then there is no one to tell.
    func proceedDespiteLowSpace() {
        lock.lock()
        let send = sendProceed
        lock.unlock()
        send?()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let send = sendCancel
        lock.unlock()
        send?()
    }

    /// Set from the worker thread once the engine call has returned.
    func markFinished() {
        lock.lock(); finished = true; lock.unlock()
    }

    var isFinished: Bool {
        lock.lock(); defer { lock.unlock() }
        return finished
    }

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    /// Ties the sink to a running operation; a cancel that came first is sent now.
    fileprivate func attach(cancel: @escaping () -> Void, proceed: @escaping () -> Void) {
        lock.lock()
        sendCancel = cancel
        sendProceed = proceed
        let already = cancelled
        lock.unlock()
        if already { cancel() }
    }

    fileprivate func detach() {
        lock.lock(); sendCancel = nil; sendProceed = nil; lock.unlock()
    }

    fileprivate func lowSpace(free: UInt64) {
        guard let onLowSpace else {
            preconditionFailure("the engine asked about free space for an operation that set no space floor")
        }
        onLowSpace(free)
    }

    fileprivate func report(done: UInt64, total: UInt64) {
        onProgress(total == 0 ? 1 : Double(done) / Double(total))
    }
}

/// An open archive, held by the engine service under `id`. A handle from
/// before the service was lost refers to nothing and fails loudly.
final class ArchiveHandle: @unchecked Sendable {
    fileprivate let id: Int64
    fileprivate let generation: Int
    /// The encrypted disk image whose device it reads, which stays
    /// attached until the service has closed that.
    fileprivate let image: AttachedImage?

    fileprivate init(id: Int64, generation: Int, image: AttachedImage?) {
        self.id = id
        self.generation = generation
        self.image = image
    }

    deinit { EngineClient.shared.close(self) }
}

struct ExtractRequest: Encodable {
    var indices: [UInt32]?
    var dest: String
    var stripPrefix: String
    var password: String?
    var quarantineFrom: String?
    /// False: names differing only in case fail before anything is written.
    /// True: the later one gets a number added.
    var renameCaseCollisions: Bool
    /// Leaves out damaged files, unless there is no other; false: the first
    /// one ends the extraction.
    var skipDamaged = false
    /// Set by `Engine.extract`: see `Engine.spaceFloor`.
    fileprivate(set) var spaceFloor: UInt64? = nil
    fileprivate(set) var askLowSpace = false
}

struct CompressRequest: Encodable {
    enum Format: String, Codable {
        case zip, tar
        case sevenZ = "7z", tarGz = "tar.gz", tarXz = "tar.xz", tarZst = "tar.zst"
    }
    enum Encryption: String, Codable { case standard, aes256 = "aes256" }
    /// `store` only packs.
    enum Level: String, Codable { case store, fast, normal, small }
    /// What to leave out.
    struct Filter: Encodable, Equatable {
        var gitIgnored = false
        var versionControl = false
        var sensitive = false
        /// Patterns as in a .gitignore, for each folder compressed.
        var names: [String] = []
        /// Items compressed whole whatever the rest says, by their full paths.
        var keep: [String] = []
    }
    var sources: [String]
    var output: String
    var format: Format
    var password: String?
    /// ZIP only, and required with a password.
    var encryption: Encryption?
    /// 7z only.
    var encryptNames: Bool
    /// Split into volumes of this many bytes.
    var volumeSize: UInt64?
    var level: Level
    /// Keeps extended attributes (Finder tags, labels, icons) and .DS_Store.
    var keepMacMetadata: Bool
    /// Changes names Windows cannot use; otherwise all are kept exactly.
    var windowsNames: Bool
    var filter = Filter()
    /// ZIP only: the archive's comment (存储为… keeps the one it had).
    var comment: String?
}

struct ScanRequest: Encodable {
    var sources: [String]
    var filter: CompressRequest.Filter
    var keepMacMetadata: Bool
}

struct UpdateRequest: Encodable {
    enum Item: Encodable {
        /// An entry of the archive at `path`, its own or a new one.
        case keep(index: UInt32, path: String)
        /// A file or folder from disk, with what it holds.
        case add(source: String, path: String)
        /// An empty folder.
        case folder(path: String)
        /// A file entry written once more at `path`.
        case copy(index: UInt32, path: String)

        private enum Key: String, CodingKey { case kind, index, path, source }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Key.self)
            switch self {
            case .keep(let index, let path):
                try c.encode("keep", forKey: .kind)
                try c.encode(index, forKey: .index)
                try c.encode(path, forKey: .path)
            case .add(let source, let path):
                try c.encode("add", forKey: .kind)
                try c.encode(source, forKey: .source)
                try c.encode(path, forKey: .path)
            case .folder(let path):
                try c.encode("folder", forKey: .kind)
                try c.encode(path, forKey: .path)
            case .copy(let index, let path):
                try c.encode("copy", forKey: .kind)
                try c.encode(index, forKey: .index)
                try c.encode(path, forKey: .path)
            }
        }
    }
    /// Everything the edited archive holds, in order.
    var items: [Item]
    /// The current password: exactly when the archive has encrypted
    /// entries and the edit needs them read.
    var password: String?
    /// A new password for the whole archive, or none.
    var protection: Protection?

    struct Protection: Encodable, Equatable {
        /// nil writes every file unencrypted.
        var password: String?
        /// ZIP only, with a password.
        var encryption: CompressRequest.Encryption?
        /// 7z only, with a password.
        var encryptNames: Bool
    }
}

private let encoder: JSONEncoder = {
    let e = JSONEncoder()
    e.keyEncodingStrategy = .convertToSnakeCase
    return e
}()

/// The connection to the engine service. Calls are synchronous: every
/// caller already runs on a worker thread.
private final class EngineClient: NSObject, EngineProgressProtocol, @unchecked Sendable {
    static let shared = EngineClient()

    private let lock = NSLock()
    private var connection: NSXPCConnection?
    /// Bumped when the service is lost; handles of an older generation are dead.
    private var generation = 0
    private var nextOperation: Int64 = 1
    private var sinks: [Int64: ProgressSink] = [:]

    private func current() -> (NSXPCConnection, Int) {
        lock.lock()
        defer { lock.unlock() }
        if let connection { return (connection, generation) }
        let c = NSXPCConnection(serviceName: EngineService.name)
        c.remoteObjectInterface = NSXPCInterface(with: EngineServiceProtocol.self)
        c.exportedInterface = NSXPCInterface(with: EngineProgressProtocol.self)
        c.exportedObject = self
        let lost: @Sendable () -> Void = { [weak self] in self?.serviceLost() }
        c.interruptionHandler = lost
        c.invalidationHandler = lost
        c.resume()
        connection = c
        return (c, generation)
    }

    /// The service crashed or was killed. In-flight calls fail through their
    /// error handlers; every open handle is now dead. The next call starts
    /// a fresh service.
    private func serviceLost() {
        lock.lock()
        defer { lock.unlock() }
        connection?.invalidationHandler = nil
        connection?.interruptionHandler = nil
        connection?.invalidate()
        connection = nil
        generation += 1
    }

    /// The app is quitting: the service closes every archive.
    func end() { serviceLost() }

    /// Runs one call and waits for its reply; also returns the service
    /// generation the call went to.
    func call<T>(_ handle: ArchiveHandle?, _ body: (EngineServiceProtocol, @escaping (T) -> Void) -> Void) throws -> (T, Int) {
        let (c, gen) = current()
        if let handle, handle.generation != gen {
            throw EngineError(.handleLost, "archive was opened by an engine service that has since ended")
        }
        var failure: Error?
        var result: T?
        guard let proxy = c.synchronousRemoteObjectProxyWithErrorHandler({ failure = $0 }) as? EngineServiceProtocol else {
            fatalError("the engine connection's proxy does not conform to EngineServiceProtocol")
        }
        body(proxy) { result = $0 }
        if let failure { throw EngineError(.serviceLost, String(describing: failure)) }
        guard let result else { throw EngineError(.serviceLost, "the engine service sent no reply") }
        return (result, gen)
    }

    /// An operation with progress and cancel; `run` gets its id.
    func operation(_ sink: ProgressSink, _ run: (Int64) throws -> Data) throws -> Data {
        lock.lock()
        let op = nextOperation
        nextOperation += 1
        sinks[op] = sink
        lock.unlock()
        sink.attach(cancel: { [weak self] in self?.cancel(op) },
                    proceed: { [weak self] in self?.proceed(op) })
        defer {
            sink.detach()
            lock.lock(); sinks[op] = nil; lock.unlock()
        }
        return try run(op)
    }

    private func cancel(_ op: Int64) {
        let (c, _) = current()
        (c.remoteObjectProxy as? EngineServiceProtocol)?.cancel(operation: op)
    }

    private func proceed(_ op: Int64) {
        let (c, _) = current()
        (c.remoteObjectProxy as? EngineServiceProtocol)?.proceedDespiteLowSpace(operation: op)
    }

    func close(_ handle: ArchiveHandle) {
        lock.lock()
        let live = handle.generation == generation ? connection : nil
        lock.unlock()
        let image = handle.image
        // The reply, or a lost service dropping it, lets go of the image.
        (live?.remoteObjectProxy as? EngineServiceProtocol)?.close(handle: handle.id) { _ = image }
    }

    /// Closes `handle` before returning; any later use of it fails.
    func closeNow(_ handle: ArchiveHandle) throws {
        let _: (Void, Int) = try call(handle) { proxy, reply in proxy.close(handle: handle.id) { reply(()) } }
    }

    func progress(operation: Int64, done: UInt64, total: UInt64) {
        lock.lock()
        let sink = sinks[operation]
        lock.unlock()
        sink?.report(done: done, total: total)
    }

    func lowSpace(operation: Int64, free: UInt64) {
        lock.lock()
        let sink = sinks[operation]
        lock.unlock()
        // A cancel can cross the question: the service then answered no and
        // the operation may already be over, which leaves nothing to ask.
        guard let sink, !sink.isCancelled else { return }
        sink.lowSpace(free: free)
    }
}

enum Engine {
    /// `image`: the file is an encrypted disk image, unlocked as this; the
    /// engine reads its device.
    static func open(_ url: URL, password: String?, image: AttachedImage? = nil) throws -> (ArchiveHandle, ArchiveInfo) {
        let ((id, envelope), gen): ((Int64, Data), Int) = try EngineClient.shared.call(nil) { proxy, reply in
            proxy.open(path: image?.device ?? url.path, password: password) { reply(($0, $1)) }
        }
        // Take ownership first, so an error after this still closes it.
        let handle = id == 0 ? nil : ArchiveHandle(id: id, generation: gen, image: image)
        guard let info = try decode(envelope, as: ArchiveInfo.self), let handle else {
            throw EngineError(.other, "open returned no archive")
        }
        return (handle, info)
    }

    /// Finds the files still whole in a damaged ZIP and opens them as an
    /// archive; the file itself stays as it is.
    static func salvage(_ url: URL, sink: ProgressSink) throws -> (ArchiveHandle, SalvageResult) {
        let client = EngineClient.shared
        var handle: ArchiveHandle?
        let envelope = try client.operation(sink) { op in
            let ((id, envelope), gen): ((Int64, Data), Int) = try client.call(nil) { proxy, reply in
                proxy.salvage(path: url.path, operation: op) { reply(($0, $1)) }
            }
            // Owned first, so an error after this still closes it.
            if id != 0 { handle = ArchiveHandle(id: id, generation: gen, image: nil) }
            return envelope
        }
        guard let r = try decode(envelope, as: SalvageResult.self), let handle else {
            throw EngineError(.other, "salvage returned no archive")
        }
        return (handle, r)
    }

    /// The app is quitting: every archive is closed.
    static func end() { EngineClient.shared.end() }

    /// Lets go of the disk image `h` reads, if it reads one, so it can be
    /// ejected; `h` is of no more use then.
    static func release(_ h: ArchiveHandle) throws {
        if h.image != nil { try EngineClient.shared.closeNow(h) }
    }

    static func setEncoding(_ h: ArchiveHandle, id: String) throws -> ArchiveInfo {
        let (envelope, _): (Data, Int) = try EngineClient.shared.call(h) { proxy, reply in
            proxy.setEncoding(handle: h.id, id: id, reply: reply)
        }
        guard let info = try decode(envelope, as: ArchiveInfo.self) else {
            throw EngineError(.other, "set_encoding returned nothing")
        }
        return info
    }

    /// Free space a file of unknown size may not take an extraction below
    /// unasked: room for the system and other apps to keep working.
    static let spaceFloor: UInt64 = {
        #if DEBUG
        // The snapshot harness raises it above the free space, so a small
        // file asks.
        if let v = ProcessInfo.processInfo.environment["PZ_SPACE_FLOOR"] {
            guard let floor = UInt64(v) else { fatalError("PZ_SPACE_FLOOR is not a byte count: \(v)") }
            return floor
        }
        #endif
        return 2 << 30
    }()

    /// The paths of the damaged files left out, with `skipDamaged`.
    @discardableResult
    static func extract(_ h: ArchiveHandle, _ req: ExtractRequest, sink: ProgressSink) throws -> [String] {
        var req = req
        req.spaceFloor = spaceFloor
        req.askLowSpace = sink.onLowSpace != nil
        let json = try encoder.encode(req)
        let client = EngineClient.shared
        let envelope = try client.operation(sink) { op in
            try client.call(h) { proxy, reply in
                proxy.extract(handle: h.id, request: json, operation: op, reply: reply)
            }.0
        }
        guard let r = try decode(envelope, as: ExtractResult.self) else {
            throw EngineError(.other, "extract returned nothing")
        }
        return r.damaged
    }

    /// Reads the whole archive and writes nothing.
    static func test(_ h: ArchiveHandle, password: String?, sink: ProgressSink) throws -> TestResult {
        let client = EngineClient.shared
        let envelope = try client.operation(sink) { op in
            try client.call(h) { proxy, reply in
                proxy.test(handle: h.id, password: password, operation: op, reply: reply)
            }.0
        }
        guard let r = try decode(envelope, as: TestResult.self) else {
            throw EngineError(.other, "test returned nothing")
        }
        return r
    }

    /// The first of `passwords` that fits an archive opened without one.
    static func fitting(_ h: ArchiveHandle, passwords: [String]) throws -> String? {
        let json = try encoder.encode(passwords)
        let (envelope, _): (Data, Int) = try EngineClient.shared.call(h) { proxy, reply in
            proxy.fitting(handle: h.id, passwords: json, reply: reply)
        }
        return try decode(envelope, as: Int.self).map { passwords[$0] }
    }

    static func update(_ h: ArchiveHandle, _ req: UpdateRequest, sink: ProgressSink) throws -> UpdateResult {
        let json = try encoder.encode(req)
        let client = EngineClient.shared
        let envelope = try client.operation(sink) { op in
            try client.call(h) { proxy, reply in
                proxy.update(handle: h.id, request: json, operation: op, reply: reply)
            }.0
        }
        guard let r = try decode(envelope, as: UpdateResult.self) else {
            throw EngineError(.other, "update returned nothing")
        }
        return r
    }

    static func scan(_ req: ScanRequest, sink: ProgressSink) throws -> ScanResult {
        let json = try encoder.encode(req)
        let client = EngineClient.shared
        let envelope = try client.operation(sink) { op in
            try client.call(nil) { proxy, reply in
                proxy.scan(request: json, operation: op, reply: reply)
            }.0
        }
        guard let r = try decode(envelope, as: ScanResult.self) else {
            throw EngineError(.other, "scan returned nothing")
        }
        return r
    }

    /// What compressing would write.
    static func list(_ req: ScanRequest, sink: ProgressSink) throws -> [Listed] {
        let json = try encoder.encode(req)
        let client = EngineClient.shared
        let envelope = try client.operation(sink) { op in
            try client.call(nil) { proxy, reply in
                proxy.list(request: json, operation: op, reply: reply)
            }.0
        }
        guard let r = try decode(envelope, as: [Listed].self) else {
            throw EngineError(.other, "list returned nothing")
        }
        return r
    }

    static func compress(_ req: CompressRequest, sink: ProgressSink) throws -> CompressResult {
        let json = try encoder.encode(req)
        let client = EngineClient.shared
        let envelope = try client.operation(sink) { op in
            try client.call(nil) { proxy, reply in
                proxy.compress(request: json, operation: op, reply: reply)
            }.0
        }
        guard let r = try decode(envelope, as: CompressResult.self) else {
            throw EngineError(.other, "compress returned nothing")
        }
        return r
    }
}
