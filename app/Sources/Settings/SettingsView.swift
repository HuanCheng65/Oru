import AppKit
import SwiftUI

/// 通用 settings (prototype Settings.dc.html). Rows for features not in this
/// build (compression presets, DMG) are left out rather than shown inert.
struct SettingsView: View {
    @AppStorage(Preferences.doubleClickKey) private var doubleClick = Preferences.DoubleClick.miniWindow.rawValue
    @AppStorage(Preferences.afterExtractKey) private var afterExtract = Preferences.AfterExtract.keep.rawValue
    @AppStorage(Preferences.destinationKey) private var destination = Preferences.Destination.besideArchive.rawValue
    @AppStorage(Preferences.customFolderKey) private var customFolder = ""

    var body: some View {
        Form {
            Picker("双击压缩包时：", selection: $doubleClick) {
                Text("打开迷你窗口").tag(Preferences.DoubleClick.miniWindow.rawValue)
                Text("直接解压").tag(Preferences.DoubleClick.extract.rawValue)
            }
            .pickerStyle(.radioGroup)

            LabeledContent("解压后，原压缩包：") {
                Picker("解压后，原压缩包：", selection: $afterExtract) {
                    Text("保留").tag(Preferences.AfterExtract.keep.rawValue)
                    Text("移到废纸篓").tag(Preferences.AfterExtract.trash.rawValue)
                }
                .labelsHidden()
                .fixedSize()
                Spacer(minLength: 0)
            }

            LabeledContent("解压到：") {
            Picker("解压到：", selection: destinationBinding) {
                Text("压缩包所在位置").tag(Preferences.Destination.besideArchive.rawValue)
                if !customFolder.isEmpty {
                    Label {
                        Text((customFolder as NSString).lastPathComponent)
                    } icon: {
                        Image(nsImage: Icons.forFile(URL(fileURLWithPath: customFolder)))
                    }
                    .tag(Preferences.Destination.custom.rawValue)
                }
                Divider()
                Text("其他位置…").tag(Self.chooseTag)
            }
            .labelsHidden()
            .fixedSize()
            Spacer(minLength: 0)
            }
        }
        .formStyle(.columns)
        .padding(EdgeInsets(top: 20, leading: 28, bottom: 24, trailing: 28))
        .frame(width: 420)
        .navigationTitle("通用")
    }

    private static let chooseTag = "choose"

    private var destinationBinding: Binding<String> {
        Binding(
            get: { destination },
            set: { new in
                if new == Self.chooseTag {
                    chooseFolder()
                } else {
                    destination = new
                }
            })
    }

    private func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        p.prompt = String(localized: "选择")
        if p.runModal() == .OK, let url = p.url {
            customFolder = url.path
            destination = Preferences.Destination.custom.rawValue
        }
    }
}
