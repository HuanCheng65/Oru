import AppKit
import FinderSync
import UniformTypeIdentifiers

/// What Settings › General shows about Oru's Finder and Quick Look
/// extensions: only what the system reports. Which of several enabled
/// Quick Look extensions actually previews a file is not reported anywhere,
/// so it is not claimed.
struct ExtensionStatus: Equatable {
    var finderMenuOn: Bool
    var quickLookOn: Bool
    /// Other apps whose enabled Quick Look extensions preview archives.
    var otherArchivePreviews: [String]

    private static let quickLookID = "moe.rion.oru.quicklook"

    /// Runs pluginkit: call off the main thread.
    static func read() throws -> ExtensionStatus {
        let lines = try pluginkit(["-m", "-v", "-p", "com.apple.quicklook.preview"]).split(separator: "\n")
        var quickLookOn = false
        var others: [String] = []
        for line in lines {
            // "+    id(version)\tuuid\tdate\tpath": "+" is switched on by the user or the app.
            guard line.hasPrefix("+") else { continue }
            let fields = line.split(separator: "\t")
            guard let idField = fields.first, let path = fields.last else {
                throw ExtensionStatusError.unreadable(String(line))
            }
            let id = idField.dropFirst().trimmingCharacters(in: .whitespaces).components(separatedBy: "(")[0]
            if id == quickLookID {
                quickLookOn = true
                continue
            }
            let appex = URL(fileURLWithPath: String(path))
            guard previewsArchives(appex), let app = containingApp(appex) else { continue }
            if !others.contains(app) { others.append(app) }
        }
        return ExtensionStatus(finderMenuOn: FIFinderSyncController.isExtensionEnabled,
                               quickLookOn: quickLookOn, otherArchivePreviews: others)
    }

    private static func previewsArchives(_ appex: URL) -> Bool {
        let attributes = Bundle(url: appex)?.object(forInfoDictionaryKey: "NSExtension") as? [String: Any]
        let types = (attributes?["NSExtensionAttributes"] as? [String: Any])?["QLSupportedContentTypes"] as? [String] ?? []
        return types.contains { UTType($0)?.conforms(to: .archive) ?? false }
    }

    private static func containingApp(_ appex: URL) -> String? {
        var url = appex
        while url.path != "/" {
            url.deleteLastPathComponent()
            if url.pathExtension == "app" {
                let name = FileManager.default.displayName(atPath: url.path)
                return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
            }
        }
        return nil
    }

    private static func pluginkit(_ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw ExtensionStatusError.pluginkit(p.terminationStatus) }
        return String(decoding: data, as: UTF8.self)
    }
}

enum ExtensionStatusError: Error, CustomStringConvertible {
    case pluginkit(Int32)
    case unreadable(String)
    var description: String {
        switch self {
        case .pluginkit(let s): "pluginkit exited with \(s)"
        case .unreadable(let line): "unreadable pluginkit line: \(line)"
        }
    }
}
