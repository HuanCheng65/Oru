import Foundation

/// macOS adds a new Finder or Quick Look extension switched off. Like other
/// archive tools, the app switches each of its own on once, at the first
/// launch that finds it; one the user turns off later stays off. Recorded
/// per extension, so one added in a later version is switched on too.
enum Extensions {
    private static let doneKey = "extensionsEnabled"

    static func enableOnce() {
        let done = Set(UserDefaults.standard.stringArray(forKey: doneKey) ?? [])
        let plugIns = Bundle.main.builtInPlugInsURL!
        let appexes: [URL]
        do {
            appexes = try FileManager.default.contentsOfDirectory(at: plugIns, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "appex" }
        } catch {
            NSLog("ProjectZip: cannot list %@: %@", plugIns.path, error.localizedDescription)
            return
        }
        let pending: [(URL, String)] = appexes.compactMap { appex in
            guard let id = Bundle(url: appex)?.bundleIdentifier else {
                NSLog("ProjectZip: %@ has no bundle identifier", appex.path)
                return nil
            }
            return done.contains(id) ? nil : (appex, id)
        }
        guard !pending.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            // Register first: on the first launch the system may not have
            // found the extension yet.
            let enabled = pending.filter { appex, id in
                pluginkit(["-a", appex.path]) && pluginkit(["-e", "use", "-i", id])
            }.map(\.1)
            guard !enabled.isEmpty else { return }
            DispatchQueue.main.async {
                let now = Set(UserDefaults.standard.stringArray(forKey: doneKey) ?? []).union(enabled)
                UserDefaults.standard.set(now.sorted(), forKey: doneKey)
            }
        }
    }

    /// False when pluginkit fails; the next launch tries again.
    private static func pluginkit(_ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
        p.arguments = args
        do {
            try p.run()
        } catch {
            NSLog("ProjectZip: cannot run pluginkit %@: %@", args.joined(separator: " "), error.localizedDescription)
            return false
        }
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            NSLog("ProjectZip: pluginkit %@ exited with %d", args.joined(separator: " "), p.terminationStatus)
            return false
        }
        return true
    }
}
