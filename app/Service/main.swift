import Foundation

// ArcEngine.xpc lives in ProjectZip.app/Contents/XPCServices; the 7-Zip
// library is embedded once, in the app's Contents/Frameworks.
let frameworks = Bundle.main.bundleURL
    .deletingLastPathComponent()  // XPCServices
    .deletingLastPathComponent()  // Contents
    .appendingPathComponent("Frameworks/lib7zarc.dylib")
guard let raw = arc_load_sevenzip(frameworks.path) else { fatalError("arccore returned no result") }
let loaded = String(cString: raw)
arc_string_free(raw)
guard loaded.hasPrefix(#"{"ok""#) else { fatalError("cannot load the 7-Zip library at \(frameworks.path): \(loaded)") }

final class Listener: NSObject, NSXPCListenerDelegate {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let server = EngineServer(connection: connection)
        connection.exportedInterface = NSXPCInterface(with: EngineServiceProtocol.self)
        connection.exportedObject = server
        connection.remoteObjectInterface = NSXPCInterface(with: EngineProgressProtocol.self)
        connection.invalidationHandler = { server.connectionEnded() }
        connection.resume()
        return true
    }
}

let delegate = Listener()
let listener = NSXPCListener.service()
listener.delegate = delegate
listener.resume()
