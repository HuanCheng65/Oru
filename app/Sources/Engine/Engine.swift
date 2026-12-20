import Foundation

// The app's side of the engine. Calls go to the engine service
// (ArcEngine.xpc, see Shared/EngineProtocol.swift) and decode its
// {"ok": …} / {"err": …} envelope; errors surface as `EngineError`.

struct ArcEntry: Decodable, Hashable {
    let index: UInt32
    let path: String
    let isDir: Bool
    /// nil when the format does not record it (a bare .bz2 or .zst stream).
    let size: UInt64?
    let packedSize: UInt64
    let mtime: Int64?
    let encrypted: Bool
}

struct EncodingChoice: Decodable, Hashable, Identifiable {
    let id: String
    let label: String
    let sample: String
}

struct EncodingInfo: Decodable, Hashable {
    let current: String
    let unsure: Bool
    let choices: [EncodingChoice]
}

struct ArchiveInfo: Decodable {
    let format: String
    let entries: [ArcEntry]
    let encoding: EncodingInfo?
    let needsPassword: Bool
    /// nil when any entry's size is unknown.
    let totalSize: UInt64?
}

struct CompressResult: Decodable {
    let files: UInt64
    /// The files written: the archive, or its volumes in order.
    let outputs: [String]
}

struct EngineError: Error, Decodable {
    enum Kind: String, Decodable {
        case needPassword = "need_password"
        case wrongPassword = "wrong_password"
        case truncated
        case missingVolume = "missing_volume"
        case unsupported
        case unsafePath = "unsafe_path"
        case nameCollision = "name_collision"
        case diskFull = "disk_full"
        case cancelled
        case other
        /// The engine service ended mid-call (a decoder crashed); never sent by the engine.
        case serviceLost = "service_lost"
        /// The archive was opened by an engine service that has since ended
        /// (while working on another archive); never sent by the engine.
        case handleLost = "handle_lost"
    }

    let kind: Kind
    let detail: String?

    init(_ kind: Kind, _ detail: String? = nil) {
        self.kind = kind
        self.detail = detail
    }
}

private struct Envelope<T: Decodable>: Decodable {
    let ok: T?
    let err: EngineError?
}

/// Decodes `null` (the `ok` value of calls that return nothing).
private struct Nothing: Decodable {}

private let decoder: JSONDecoder = {
    let d = JSONDecoder()
    d.keyDecodingStrategy = .convertFromSnakeCase
    return d
}()

private func decode<T: Decodable>(_ envelope: Data, as: T.Type) throws -> T? {
    let env = try decoder.decode(Envelope<T>.self, from: envelope)
    if let err = env.err { throw err }
    return env.ok
}

/// Receives progress from the engine service and carries a cancel back to it.
final class ProgressSink: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var finished = false
    /// Sends the cancel to the service once the operation has started there.
    private var sendCancel: (() -> Void)?
    private let onProgress: @Sendable (Double) -> Void

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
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
    fileprivate func attach(_ send: @escaping () -> Void) {
        lock.lock()
        sendCancel = send
        let already = cancelled
        lock.unlock()
        if already { send() }
    }

    fileprivate func detach() {
        lock.lock(); sendCancel = nil; lock.unlock()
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

    fileprivate init(id: Int64, generation: Int) {
        self.id = id
        self.generation = generation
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
}

struct CompressRequest: Encodable {
    enum Format: String, Encodable { case zip, sevenZ = "7z" }
    enum Encryption: String, Encodable { case standard, aes256 = "aes256" }
    enum Level: String, Encodable { case fast, normal, small }
    var sources: [String]
    var output: String
    var format: Format
    var password: String?
    /// ZIP only, and required with a password.
    var encryption: Encryption?
    /// 7z only.
    var encryptNames: Bool
    /// 7z only: split into volumes of this many bytes.
    var volumeSize: UInt64?
    var level: Level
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
        sink.attach { [weak self] in self?.cancel(op) }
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

    func close(_ handle: ArchiveHandle) {
        lock.lock()
        let live = handle.generation == generation ? connection : nil
        lock.unlock()
        (live?.remoteObjectProxy as? EngineServiceProtocol)?.close(handle: handle.id)
    }

    func progress(operation: Int64, done: UInt64, total: UInt64) {
        lock.lock()
        let sink = sinks[operation]
        lock.unlock()
        sink?.report(done: done, total: total)
    }
}

enum Engine {
    static func open(_ url: URL, password: String?) throws -> (ArchiveHandle, ArchiveInfo) {
        let ((id, envelope), gen): ((Int64, Data), Int) = try EngineClient.shared.call(nil) { proxy, reply in
            proxy.open(path: url.path, password: password) { reply(($0, $1)) }
        }
        // Take ownership first, so an error after this still closes it.
        let handle = id == 0 ? nil : ArchiveHandle(id: id, generation: gen)
        guard let info = try decode(envelope, as: ArchiveInfo.self), let handle else {
            throw EngineError(.other, "open returned no archive")
        }
        return (handle, info)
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

    static func extract(_ h: ArchiveHandle, _ req: ExtractRequest, sink: ProgressSink) throws {
        let json = try encoder.encode(req)
        let client = EngineClient.shared
        let envelope = try client.operation(sink) { op in
            try client.call(h) { proxy, reply in
                proxy.extract(handle: h.id, request: json, operation: op, reply: reply)
            }.0
        }
        _ = try decode(envelope, as: Nothing.self)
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
