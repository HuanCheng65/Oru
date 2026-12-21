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
            EditCommands(state: AppState.shared)
            EncodingCommand(state: AppState.shared)
            GoCommands(state: AppState.shared)
            // No sidebar and no help book: drop the default items that would do nothing.
            CommandGroup(replacing: .sidebar) {}
            CommandGroup(replacing: .help) {}
        }
    }
}

/// 文件 menu's commands for editing an archive, as Finder places its own
/// (新建文件夹, 重新命名, 移到废纸篓), and a document's 存储 commands, for the
/// key workspace window.
struct EditCommands: Commands {
    @ObservedObject var state: AppState

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Divider()
            Button("New Folder") { state.keyWorkspace?.newFolder() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!state.canEdit)
            Button("Duplicate") { state.keyWorkspace?.duplicateSelected() }
                .keyboardShortcut("d")
                .disabled(!state.canEdit || state.selectionCount == 0)
            Button("Rename") { state.keyWorkspace?.renameSelected() }
                .disabled(!state.canEdit || state.selectionCount != 1)
            Button("Delete") { state.keyWorkspace?.deleteSelected() }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(!state.canEdit || state.selectionCount == 0)
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save") { state.keyWorkspace?.session.save() }
                .keyboardShortcut("s")
                .disabled(!state.isEdited || !state.canEdit)
            Button("Save As…") { state.keyWorkspace?.saveAs() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!state.isEdited || !state.canEdit)
            Button("Revert to Saved") { state.keyWorkspace?.session.revert() }
                .disabled(!state.isEdited || !state.canEdit)
            Divider()
            Button("Set Password…") { state.keyWorkspace?.askPassword() }
                .disabled(!state.canEdit)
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
