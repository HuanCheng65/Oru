import SwiftUI

@main
struct OruApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Settings {
            SettingsView()
        }
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Oru") { delegate.showAbout() }
            }
            CommandGroup(replacing: .newItem) {
                Button("Open…") { delegate.showOpenPanel() }
                    .keyboardShortcut("o")
                Button("Compress…") { delegate.showCompressPanel() }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
            }
            EncodingCommand(state: AppState.shared)
            GoCommands(state: AppState.shared)
            // No sidebar and no help book: drop the default items that would do nothing.
            CommandGroup(replacing: .sidebar) {}
            CommandGroup(replacing: .help) {}
        }
    }
}

/// 前往: moving between folders of the current archive window. A menu key
/// equivalent comes before the list, which would otherwise take ⌘↑ itself.
struct GoCommands: Commands {
    @ObservedObject var state: AppState

    var body: some Commands {
        CommandMenu("Go") {
            Button("Back") { state.keySession?.goBack() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!state.canGoBack)
            Button("Forward") { state.keySession?.goForward() }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!state.canGoForward)
            Button("Enclosing Folder") { state.keySession?.goUp() }
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(!state.canGoUp)
        }
    }
}

/// 显示 › 更改编码…: available whenever the archive has legacy file names,
/// including when detection was confident and no banner is shown. It opens
/// the same menu as the banner's button.
struct EncodingCommand: Commands {
    @ObservedObject var state: AppState

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Button("Change Encoding…") {
                NotificationCenter.default.post(name: .showEncodingMenu, object: state.keySession)
            }
            .disabled(!state.canChangeEncoding)
        }
    }
}
