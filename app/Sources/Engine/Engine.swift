import Foundation

// Swift side of core/include/arccore.h. Every call decodes the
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

private func take<T: Decodable>(_ raw: UnsafeMutablePointer<CChar>?, as: T.Type) throws -> T? {
    guard let raw else { throw EngineError(.other, "engine returned no result") }
    defer { arc_string_free(raw) }
    let data = Data(bytes: raw, count: strlen(raw))
    let env = try decoder.decode(Envelope<T>.self, from: data)
    if let err = env.err { throw err }
    return env.ok
}

/// Receives progress from engine worker threads.
final class ProgressSink: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private let onProgress: @Sendable (Double) -> Void

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
    }

    private var finished = false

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

    fileprivate func report(done: UInt64, total: UInt64) -> Bool {
        onProgress(total == 0 ? 1 : Double(done) / Double(total))
        return !isCancelled
    }
}

private let progressCallback: ArcProgressFn = { ctx, done, total in
    guard let ctx else { return true }
    return Unmanaged<ProgressSink>.fromOpaque(ctx).takeUnretainedValue().report(done: done, total: total)
}

/// An open archive. The engine allows one operation per handle at a time;
/// the lock serializes callers (e.g. a drag-out while extracting).
final class ArchiveHandle: @unchecked Sendable {
    private let ptr: OpaquePointer
    private let lock = NSLock()

    fileprivate init(_ ptr: OpaquePointer) { self.ptr = ptr }

    fileprivate func with<T>(_ body: (OpaquePointer) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(ptr)
    }

    deinit { arc_close(ptr) }
}

struct ExtractRequest: Encodable {
    var indices: [UInt32]?
    var dest: String
    var stripPrefix: String
    var password: String?
    var quarantineFrom: String?
}

struct CompressRequest: Encodable {
    enum Encryption: String, Encodable { case standard, aes256 = "aes256" }
    enum Level: String, Encodable { case fast, normal, small }
    var sources: [String]
    var output: String
    var password: String?
    var encryption: Encryption?
    var level: Level
}

private let encoder: JSONEncoder = {
    let e = JSONEncoder()
    e.keyEncodingStrategy = .convertToSnakeCase
    return e
}()

enum Engine {
    static func configure() {
        // Embedded by the "Embed 7-Zip library" build phase.
        guard let url = Bundle.main.privateFrameworksURL?.appendingPathComponent("lib7zarc.dylib") else {
            fatalError("the app bundle has no Frameworks folder")
        }
        do {
            _ = try take(arc_load_sevenzip(url.path), as: Nothing.self)
        } catch {
            fatalError("cannot load the 7-Zip library at \(url.path): \(error)")
        }
    }

    static func open(_ url: URL, password: String?) throws -> (ArchiveHandle, ArchiveInfo) {
        var out: OpaquePointer?
        let raw = url.path.withCString { p in
            if let password {
                return password.withCString { arc_open(p, $0, &out) }
            }
            return arc_open(p, nil, &out)
        }
        let info = try take(raw, as: ArchiveInfo.self)
        guard let out, let info else { throw EngineError(.other, "open returned no handle") }
        return (ArchiveHandle(out), info)
    }

    static func setEncoding(_ h: ArchiveHandle, id: String) throws -> ArchiveInfo {
        let raw = h.with { ptr in id.withCString { arc_set_encoding(ptr, $0) } }
        guard let info = try take(raw, as: ArchiveInfo.self) else {
            throw EngineError(.other, "set_encoding returned nothing")
        }
        return info
    }

    static func extract(_ h: ArchiveHandle, _ req: ExtractRequest, sink: ProgressSink) throws {
        let json = String(decoding: try encoder.encode(req), as: UTF8.self)
        let ctx = Unmanaged.passRetained(sink)
        defer { ctx.release() }
        let raw = h.with { ptr in json.withCString { arc_extract(ptr, $0, progressCallback, ctx.toOpaque()) } }
        _ = try take(raw, as: Nothing.self)
    }

    static func compress(_ req: CompressRequest, sink: ProgressSink) throws -> CompressResult {
        let json = String(decoding: try encoder.encode(req), as: UTF8.self)
        let ctx = Unmanaged.passRetained(sink)
        defer { ctx.release() }
        let raw = json.withCString { arc_compress($0, progressCallback, ctx.toOpaque()) }
        guard let r = try take(raw, as: CompressResult.self) else {
            throw EngineError(.other, "compress returned nothing")
        }
        return r
    }
}
