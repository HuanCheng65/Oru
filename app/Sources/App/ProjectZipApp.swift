import SwiftUI

@main
struct ProjectZipApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Settings {
            SettingsView()
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("打开…") { delegate.showOpenPanel() }
                    .keyboardShortcut("o")
                Button("压缩…") { delegate.showCompressPanel() }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
            }
            EncodingCommands(state: AppState.shared)
            // No sidebar and no help book: drop the default items that would do nothing.
            CommandGroup(replacing: .sidebar) {}
            CommandGroup(replacing: .help) {}
        }
    }
}

/// 显示 › 文件名编码: always available for archives with legacy names, even
/// when detection was confident and no banner is shown.
struct EncodingCommands: Commands {
    @ObservedObject var state: AppState

    var body: some Commands {
        CommandGroup(after: .toolbar) {
            Menu("文件名编码") {
                if let s = state.keySession, let enc = s.encoding {
                    ForEach(enc.choices) { c in
                        Toggle(c.label, isOn: Binding(get: { c.id == enc.current }, set: { _ in s.setEncoding(c.id) }))
                    }
                }
            }
            .disabled(state.keySession?.encoding == nil)
        }
    }
}
