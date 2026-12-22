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
                CheckForUpdatesButton(updates: Updates.shared)
            }
            CommandGroup(replacing: .newItem) {
                Button("Open…") { delegate.showOpenPanel() }
                    .keyboardShortcut("o")
                RecentMenu(state: AppState.shared) { delegate.handle([$0]) }
                Button("Compress…") { delegate.showCompressPanel() }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
            }
            EditCommands(state: AppState.shared)
            ViewCommands(state: AppState.shared)
            EncodingCommand(state: AppState.shared)
            GoCommands(state: AppState.shared)
            // 显示 › 自定义工具栏… for the workspace's toolbar.
            ToolbarCommands()
            // No sidebar and no help book: drop the default items that would do nothing.
            CommandGroup(replacing: .sidebar) {}
            CommandGroup(replacing: .help) {}
        }
    }
}

/// 文件 › 打开最近使用.
private struct RecentMenu: View {
    @ObservedObject var state: AppState
    let open: (URL) -> Void

    var body: some View {
        Menu("Open Recent") {
            ForEach(state.recent, id: \.self) { url in
                Button { open(url) } label: {
                    Label {
                        Text(verbatim: title(of: url))
                    } icon: {
                        Image(nsImage: icon(of: url))
                    }
                }
            }
            Divider()
            Button("Clear Menu") { state.clearRecent() }
                .disabled(state.recent.isEmpty)
        }
    }

    /// Its folder too, where two have the same name.
    private func title(of url: URL) -> String {
        let name = url.lastPathComponent
        guard state.recent.filter({ $0.lastPathComponent == name }).count > 1 else { return name }
        return "\(name) — \(FileManager.default.displayName(atPath: url.deletingLastPathComponent().path))"
    }

    private func icon(of url: URL) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        icon.size = NSSize(width: 16, height: 16)
        return icon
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
            // On where edits are refused for the format alone: they say how to edit it.
            Button("New Folder") { state.keyWorkspace?.newFolder() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!(state.canEdit || state.explainsReadOnly))
            Button("Duplicate") { state.keyWorkspace?.duplicateSelected() }
                .keyboardShortcut("d")
                .disabled(!(state.canEdit || state.explainsReadOnly) || state.selectionCount == 0)
            Button("Rename") { state.keyWorkspace?.renameSelected() }
                .disabled(!(state.canEdit || state.explainsReadOnly) || state.selectionCount != 1)
            Button("Delete") { state.keyWorkspace?.deleteSelected() }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(!(state.canEdit || state.explainsReadOnly) || state.selectionCount == 0)
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save") { state.keyWorkspace?.session.save() }
                .keyboardShortcut("s")
                .disabled(!state.canSave)
            Button("Save As…") { state.keyWorkspace?.saveAs() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!state.canSaveAs)
            Button("Revert to Saved") { state.keyWorkspace?.session.revert() }
                .disabled(!state.canSave)
            Divider()
            Button("Set Password…") { state.keyWorkspace?.askPassword() }
                .disabled(!state.canSetPassword)
            Button("Test Archive") { state.keySession?.test() }
                .disabled(!state.canTest)
            Button("Mount") { state.keySession?.mount() }
                .disabled(!state.canMount)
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

/// 显示 › how a workspace shows its archive, with Finder's keys, and the
/// order of its items.
struct ViewCommands: Commands {
    @ObservedObject var state: AppState

    var body: some Commands {
        CommandGroup(before: .toolbar) {
            mode(.icons, "as Icons", key: "1")
            mode(.list, "as List", key: "2")
            mode(.columns, "as Columns", key: "3")
            mode(.gallery, "as Gallery", key: "4")
            Divider()
            Menu("Sort By") {
                ForEach(SortOrder.Key.allCases, id: \.self) { key in
                    Toggle(key.title, isOn: Binding(get: { state.sort?.key == key },
                                                    set: { _ in state.keyWorkspace?.session.sort = .choosing(key) }))
                }
            }
            .disabled(state.sort == nil)
            Divider()
        }
    }

    private func mode(_ mode: ArchiveSession.ViewMode, _ title: LocalizedStringKey, key: KeyEquivalent) -> some View {
        Toggle(title, isOn: Binding(get: { state.viewMode == mode },
                                    set: { _ in state.keyWorkspace?.session.setViewMode(mode) }))
            .keyboardShortcut(key)
            .disabled(state.viewMode == nil)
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

private struct CheckForUpdatesButton: View {
    @ObservedObject var updates: Updates

    var body: some View {
        Button("Check for Updates…") { updates.check() }
            .disabled(!updates.canCheck)
    }
}
