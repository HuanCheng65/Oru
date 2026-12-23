import Foundation

// The interface between the app and its engine service (ArcEngine.xpc).
// The service parses untrusted archives in its own process, so a crash in
// a decoder ends that process, not the app. Results travel as the engine's
// own JSON envelope ({"ok": …} / {"err": …}); file data never crosses the
// connection: the service reads and writes the user's files itself.

enum EngineService {
    static let name = "moe.rion.oru.engine"
}

@objc protocol EngineServiceProtocol {
    /// Opens an archive. `handle` is 0 when the envelope carries an error.
    func open(path: String, password: String?, reply: @escaping (_ handle: Int64, _ envelope: Data) -> Void)
    /// Opens what is whole in a damaged ZIP, tar, RAR or 7z: the engine's SalvageResult.
    func salvage(path: String, operation: Int64, reply: @escaping (_ handle: Int64, _ envelope: Data) -> Void)
    func setEncoding(handle: Int64, id: String, reply: @escaping (_ envelope: Data) -> Void)
    /// `request` is the engine's ExtractRequest JSON. Progress arrives through
    /// EngineProgressProtocol under `operation` until the reply.
    func extract(handle: Int64, request: Data, operation: Int64, reply: @escaping (_ envelope: Data) -> Void)
    func test(handle: Int64, password: String?, operation: Int64, reply: @escaping (_ envelope: Data) -> Void)
    /// `passwords` is a JSON array of strings; the reply names the first that fits.
    func fitting(handle: Int64, passwords: Data, reply: @escaping (_ envelope: Data) -> Void)
    /// `request` is the engine's ScanRequest JSON.
    func scan(request: Data, operation: Int64, reply: @escaping (_ envelope: Data) -> Void)
    /// `request` is a ScanRequest; the reply lists what compressing would write.
    func list(request: Data, operation: Int64, reply: @escaping (_ envelope: Data) -> Void)
    func compress(request: Data, operation: Int64, reply: @escaping (_ envelope: Data) -> Void)
    /// `request` is the engine's UpdateRequest JSON. The edited archive is
    /// written beside the original, which the app then replaces with it.
    func update(handle: Int64, request: Data, operation: Int64, reply: @escaping (_ envelope: Data) -> Void)
    /// Asks a running operation to stop; its reply then carries "cancelled".
    /// An operation waiting on a low-space question stops too.
    func cancel(operation: Int64)
    /// The answer to lowSpace: go on writing.
    func proceedDespiteLowSpace(operation: Int64)
    /// Replies once the archive's files are closed.
    func close(handle: Int64, reply: @escaping () -> Void)
}

/// Exported by the app on the same connection.
@objc protocol EngineProgressProtocol {
    func progress(operation: Int64, done: UInt64, total: UInt64)
    /// A file of unknown size has brought free space below the request's
    /// space_floor. The operation waits for proceedDespiteLowSpace or cancel.
    func lowSpace(operation: Int64, free: UInt64)
}
