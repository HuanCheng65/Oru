import Foundation

/// The engine behind one connection from the app. Every call runs on a
/// worker queue, so the connection stays free to deliver cancel() while an
/// extraction runs.
final class EngineServer: NSObject, EngineServiceProtocol, @unchecked Sendable {
    private let connection: NSXPCConnection
    private let lock = NSLock()
    private var handles: [Int64: Handle] = [:]
    private var nextHandle: Int64 = 1
    private var cancelled: Set<Int64> = []
    /// Operations in flight, so a lost app can stop them.
    private var running: Set<Int64> = []
    /// The app is gone: nothing will read replies or clean up after us.
    private var ended = false
    /// Operations waiting for the answer to a low-space question.
    private var asks: [Int64: Ask] = [:]
    private let work = DispatchQueue(label: "moe.rion.oru.engine.work", qos: .userInitiated, attributes: .concurrent)

    init(connection: NSXPCConnection) {
        self.connection = connection
    }

    /// One open archive. The engine allows one operation per archive at a
    /// time; the lock serializes them (a drag-out while extracting).
    final class Handle {
        let ptr: OpaquePointer
        let lock = NSLock()
        init(_ ptr: OpaquePointer) { self.ptr = ptr }
        deinit { arc_close(ptr) }
    }

    // MARK: - Calls

    func open(path: String, password: String?, reply: @escaping (Int64, Data) -> Void) {
        work.async {
            var out: OpaquePointer?
            let raw = path.withCString { p in
                if let password {
                    return password.withCString { arc_open(p, $0, &out) }
                }
                return arc_open(p, nil, &out)
            }
            let envelope = Self.take(raw)
            guard let out else { reply(0, envelope); return }
            reply(self.register(Handle(out)), envelope)
        }
    }

    func salvage(path: String, operation: Int64, reply: @escaping (Int64, Data) -> Void) {
        work.async {
            let op = Unmanaged.passRetained(Operation(id: operation, server: self))
            defer { op.release() }
            self.start(operation)
            var out: OpaquePointer?
            let raw = path.withCString { arc_salvage($0, progressCallback, op.toOpaque(), &out) }
            _ = self.finish(operation)
            let envelope = Self.take(raw)
            guard let out else { reply(0, envelope); return }
            reply(self.register(Handle(out)), envelope)
        }
    }

    func setEncoding(handle: Int64, id: String, reply: @escaping (Data) -> Void) {
        work.async {
            guard let h = self.handle(handle) else { reply(Self.unknownHandle(handle)); return }
            h.lock.lock()
            defer { h.lock.unlock() }
            reply(Self.take(id.withCString { arc_set_encoding(h.ptr, $0) }))
        }
    }

    func extract(handle: Int64, request: Data, operation: Int64, reply: @escaping (Data) -> Void) {
        work.async {
            guard let h = self.handle(handle) else { reply(Self.unknownHandle(handle)); return }
            let op = Unmanaged.passRetained(Operation(id: operation, server: self))
            defer { op.release() }
            self.start(operation)
            h.lock.lock()
            let raw = String(decoding: request, as: UTF8.self).withCString {
                arc_extract(h.ptr, $0, progressCallback, lowSpaceCallback, op.toOpaque())
            }
            h.lock.unlock()
            if self.finish(operation) {
                Self.removeOrphanedDestination(request)
            }
            reply(Self.take(raw))
        }
    }

    func test(handle: Int64, password: String?, operation: Int64, reply: @escaping (Data) -> Void) {
        work.async {
            guard let h = self.handle(handle) else { reply(Self.unknownHandle(handle)); return }
            let op = Unmanaged.passRetained(Operation(id: operation, server: self))
            defer { op.release() }
            self.start(operation)
            h.lock.lock()
            let raw = if let password {
                password.withCString { arc_test(h.ptr, $0, progressCallback, op.toOpaque()) }
            } else {
                arc_test(h.ptr, nil, progressCallback, op.toOpaque())
            }
            h.lock.unlock()
            // Nothing was written, so a lost app leaves nothing behind.
            _ = self.finish(operation)
            reply(Self.take(raw))
        }
    }

    func fitting(handle: Int64, passwords: Data, reply: @escaping (Data) -> Void) {
        work.async {
            guard let h = self.handle(handle) else { reply(Self.unknownHandle(handle)); return }
            h.lock.lock()
            defer { h.lock.unlock() }
            reply(Self.take(String(decoding: passwords, as: UTF8.self).withCString { arc_fitting(h.ptr, $0) }))
        }
    }

    func scan(request: Data, operation: Int64, reply: @escaping (Data) -> Void) {
        work.async {
            let op = Unmanaged.passRetained(Operation(id: operation, server: self))
            defer { op.release() }
            self.start(operation)
            let raw = String(decoding: request, as: UTF8.self).withCString {
                arc_scan($0, progressCallback, op.toOpaque())
            }
            _ = self.finish(operation)
            reply(Self.take(raw))
        }
    }

    func list(request: Data, operation: Int64, reply: @escaping (Data) -> Void) {
        work.async {
            let op = Unmanaged.passRetained(Operation(id: operation, server: self))
            defer { op.release() }
            self.start(operation)
            let raw = String(decoding: request, as: UTF8.self).withCString {
                arc_list($0, progressCallback, op.toOpaque())
            }
            _ = self.finish(operation)
            reply(Self.take(raw))
        }
    }

    func compress(request: Data, operation: Int64, reply: @escaping (Data) -> Void) {
        work.async {
            let op = Unmanaged.passRetained(Operation(id: operation, server: self))
            defer { op.release() }
            self.start(operation)
            let raw = String(decoding: request, as: UTF8.self).withCString {
                arc_compress($0, progressCallback, op.toOpaque())
            }
            if self.finish(operation) {
                Self.removeOrphanedCompressStaging(request)
            }
            reply(Self.take(raw))
        }
    }

    func update(handle: Int64, request: Data, operation: Int64, reply: @escaping (Data) -> Void) {
        work.async {
            guard let h = self.handle(handle) else { reply(Self.unknownHandle(handle)); return }
            let op = Unmanaged.passRetained(Operation(id: operation, server: self))
            defer { op.release() }
            self.start(operation)
            h.lock.lock()
            let raw = String(decoding: request, as: UTF8.self).withCString {
                arc_update(h.ptr, $0, progressCallback, op.toOpaque())
            }
            h.lock.unlock()
            let envelope = Self.take(raw)
            if self.finish(operation) {
                Self.removeOrphanedUpdateOutput(envelope)
            }
            reply(envelope)
        }
    }

    func cancel(operation: Int64) {
        lock.lock()
        cancelled.insert(operation)
        answer(operation, proceed: false)
        lock.unlock()
    }

    func proceedDespiteLowSpace(operation: Int64) {
        lock.lock()
        answer(operation, proceed: true)
        lock.unlock()
    }

    func close(handle: Int64, reply: @escaping () -> Void) {
        lock.lock()
        var closed = handles.removeValue(forKey: handle)
        let nowEmpty = handles.isEmpty
        lock.unlock()
        if closed != nil && nowEmpty { KeepAlive.release() }
        closed = nil
        reply()
    }

    /// The app went away: stop what it started and drop what it had open.
    func connectionEnded() {
        lock.lock()
        ended = true
        cancelled.formUnion(running)
        for id in Array(asks.keys) { answer(id, proceed: false) }
        let had = !handles.isEmpty
        handles.removeAll()
        lock.unlock()
        if had { KeepAlive.release() }
    }

    // MARK: - Bookkeeping

    private func register(_ h: Handle) -> Int64 {
        lock.lock()
        let id = nextHandle
        nextHandle += 1
        let wasEmpty = handles.isEmpty
        handles[id] = h
        lock.unlock()
        if wasEmpty { KeepAlive.hold() }
        return id
    }

    private func handle(_ id: Int64) -> Handle? {
        lock.lock()
        defer { lock.unlock() }
        return handles[id]
    }

    fileprivate func isCancelled(_ operation: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled.contains(operation)
    }

    private func start(_ operation: Int64) {
        lock.lock()
        running.insert(operation)
        if ended { cancelled.insert(operation) }
        lock.unlock()
    }

    /// Returns true when the app was lost while the operation ran.
    private func finish(_ operation: Int64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        running.remove(operation)
        cancelled.remove(operation)
        return ended
    }

    /// The extraction's destination is the app's staging folder, which the
    /// app removes when an extraction fails. With the app gone that cleanup
    /// never comes, so the service does it, or a hidden partial copy stays
    /// next to the user's archive.
    private static func removeOrphanedDestination(_ request: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
              let dest = obj["dest"] as? String else {
            NSLog("ArcEngine: extract request without dest; nothing to clean up")
            return
        }
        do {
            try FileManager.default.removeItem(atPath: dest)
        } catch {
            NSLog("ArcEngine: could not remove orphaned staging folder %@: %@", dest, error.localizedDescription)
        }
    }

    /// One question to the app, answered once.
    private final class Ask {
        let answered = DispatchSemaphore(value: 0)
        var proceed = false
    }

    /// Wakes an operation waiting on a low-space question. Call with `lock` held.
    private func answer(_ operation: Int64, proceed: Bool) {
        guard let ask = asks.removeValue(forKey: operation) else { return }
        ask.proceed = proceed
        ask.answered.signal()
    }

    /// Asks the app whether to go on, and waits for its answer. A cancel or
    /// the app's loss is a no; one that came first answers at once.
    fileprivate func askLowSpace(_ operation: Int64, _ free: UInt64) -> Bool {
        let ask = Ask()
        lock.lock()
        if ended || cancelled.contains(operation) {
            lock.unlock()
            return false
        }
        asks[operation] = ask
        lock.unlock()
        (connection.remoteObjectProxy as? EngineProgressProtocol)?.lowSpace(operation: operation, free: free)
        ask.answered.wait()
        return ask.proceed
    }

    fileprivate func progress(_ operation: Int64, _ done: UInt64, _ total: UInt64) {
        (connection.remoteObjectProxy as? EngineProgressProtocol)?.progress(operation: operation, done: done, total: total)
    }

    private static func take(_ raw: UnsafeMutablePointer<CChar>?) -> Data {
        // The engine answers every call with a string; nil is a broken build.
        guard let raw else { fatalError("arccore returned no result") }
        defer { arc_string_free(raw) }
        return Data(bytes: raw, count: strlen(raw))
    }

    /// An edited archive is written beside the original for the app to move
    /// into place; with the app gone it never will, so the service removes
    /// it. Only the engine's hidden ".partial" files are removed.
    private static func removeOrphanedUpdateOutput(_ envelope: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: envelope) as? [String: Any] else {
            NSLog("ArcEngine: update reply is not JSON; nothing to clean up")
            return
        }
        // A failed update left nothing behind.
        guard let ok = obj["ok"] as? [String: Any] else { return }
        guard let output = ok["output"] as? String, output.hasSuffix(".partial") else {
            NSLog("ArcEngine: update result names no .partial output; left in place")
            return
        }
        do {
            try FileManager.default.removeItem(atPath: output)
        } catch {
            NSLog("ArcEngine: could not remove orphaned edited archive %@: %@", output, error.localizedDescription)
        }
    }

    /// The app writes compressions into a hidden ".compressing" folder and
    /// removes it afterwards; with the app gone the service does. Only a
    /// folder with that suffix is removed, never a folder of the user's.
    private static func removeOrphanedCompressStaging(_ request: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: request) as? [String: Any],
              let output = obj["output"] as? String else {
            NSLog("ArcEngine: compress request without output; nothing to clean up")
            return
        }
        let staging = URL(fileURLWithPath: output).deletingLastPathComponent()
        guard staging.lastPathComponent.hasSuffix(".compressing") else {
            NSLog("ArcEngine: %@ is not a compress staging folder; left in place", staging.path)
            return
        }
        do {
            try FileManager.default.removeItem(at: staging)
        } catch {
            NSLog("ArcEngine: could not remove orphaned staging folder %@: %@", staging.path, error.localizedDescription)
        }
    }

    private static func unknownHandle(_ id: Int64) -> Data {
        Data(#"{"err":{"kind":"other","detail":"archive handle \#(id) is not open in the engine service"}}"#.utf8)
    }
}

/// Context handed through the engine's progress callback.
private final class Operation {
    let id: Int64
    weak var server: EngineServer?
    init(id: Int64, server: EngineServer) {
        self.id = id
        self.server = server
    }
}

private let progressCallback: ArcProgressFn = { ctx, done, total in
    guard let ctx else { fatalError("progress callback without context") }
    let op = Unmanaged<Operation>.fromOpaque(ctx).takeUnretainedValue()
    guard let server = op.server else { return false }
    server.progress(op.id, done, total)
    return !server.isCancelled(op.id)
}

private let lowSpaceCallback: ArcLowSpaceFn = { ctx, free in
    guard let ctx else { fatalError("low-space callback without context") }
    let op = Unmanaged<Operation>.fromOpaque(ctx).takeUnretainedValue()
    guard let server = op.server else { return false }
    return server.askLowSpace(op.id, free)
}

/// While any archive is open, the service must not exit for being idle:
/// the app holds handles into this process.
enum KeepAlive {
    private static let lock = NSLock()
    private static var count = 0

    static func hold() {
        lock.lock()
        defer { lock.unlock() }
        if count == 0 { xpc_transaction_begin() }
        count += 1
    }

    static func release() {
        lock.lock()
        defer { lock.unlock() }
        precondition(count > 0, "keep-alive released more often than held")
        count -= 1
        if count == 0 { xpc_transaction_end() }
    }
}
