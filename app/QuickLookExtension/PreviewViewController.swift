import AppKit
import Quartz
import SwiftUI

/// Space-bar preview of an archive: what is inside, as a folder tree. The
/// engine runs in this process (the extension is already its own sandboxed
/// process); nothing is extracted.
final class PreviewViewController: NSViewController, QLPreviewingController {
    override func loadView() {
        view = NSView()
    }

    func preparePreviewOfFile(at url: URL) async throws {
        let content: PreviewContent
        if PreviewContent.isVolume(url) {
            content = .volume
        } else if let cap = try PreviewContent.streamCap(for: url) {
            content = .tooLarge(cap)
        } else {
            // Listing reads the archive: keep it off the main thread.
            let r = await Task.detached(priority: .userInitiated) { Result { try LocalEngine.list(url) } }.value
            switch r {
            case .success(let info):
                content = .listed(info)
            case .failure(let e as EngineError) where e.kind == .needPassword:
                content = .namesEncrypted
            case .failure(let e):
                // Quick Look shows its generic preview (icon, size, date).
                throw e
            }
        }
        let host = NSHostingView(rootView: PreviewView(content: content))
        host.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.topAnchor.constraint(equalTo: view.topAnchor),
            host.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        preferredContentSize = content.preferredSize
    }
}

/// arccore called directly, as the engine service does.
enum LocalEngine {
    /// The extension's own copy of the 7-Zip library (see project.yml).
    private static let loaded: Result<Void, EngineError> = {
        let lib = Bundle.main.privateFrameworksURL!.appendingPathComponent("lib7zarc.dylib")
        do {
            _ = try decode(take(arc_load_sevenzip(lib.path)), as: Nothing.self)
            return .success(())
        } catch let e as EngineError {
            return .failure(e)
        } catch {
            return .failure(EngineError(.other, "loading \(lib.path): \(error)"))
        }
    }()

    static func list(_ url: URL) throws -> ArchiveInfo {
        try loaded.get()
        var handle: OpaquePointer?
        let envelope = take(url.path.withCString { arc_open($0, nil, &handle) })
        defer { if let handle { arc_close(handle) } }
        guard let info = try decode(envelope, as: ArchiveInfo.self) else {
            throw EngineError(.other, "open returned no archive")
        }
        return info
    }

    private static func take(_ raw: UnsafeMutablePointer<CChar>?) -> Data {
        // The engine answers every call with a string; nil is a broken build.
        guard let raw else { fatalError("arccore returned no result") }
        defer { arc_string_free(raw) }
        return Data(bytes: raw, count: strlen(raw))
    }
}
