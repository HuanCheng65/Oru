import Foundation

/// macOS adds a new Finder or Quick Look extension switched off. Like other
/// archive tools, the app switches its own on once, at the first launch
/// that finds them; one the user turns off later stays off.
enum Extensions {
    private static let doneKey = "extensionsEnabled"

    static func enableOnce() {
        guard !UserDefaults.standard.bool(forKey: doneKey) else { return }
        let plugIns = Bundle.main.builtInPlugInsURL!
        let appexes: [URL]
        do {
            appexes = try FileManager.default.contentsOfDirectory(at: plugIns, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "appex" }
        } catch {
            NSLog("ProjectZip: cannot list %@: %@", plugIns.path, error.localizedDescription)
            return
        }
        DispatchQueue.global(qos: .utility).async {
            var allDone = true
            for appex in appexes {
                guard let id = Bundle(url: appex)?.bundleIdentifier else {
                    NSLog("ProjectZip: %@ has no bundle identifier", appex.path)
                    allDone = false
                    continue
                }
                // Register first: on the first launch the system may not
                // have found the extension yet.
                allDone = pluginkit(["-a", appex.path]) && pluginkit(["-e", "use", "-i", id]) && allDone
            }
            if allDone {
                DispatchQueue.main.async { UserDefaults.standard.set(true, forKey: doneKey) }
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
