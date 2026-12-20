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
            Picker("When you double-click an archive:", selection: $doubleClick) {
                Text("Open the mini window").tag(Preferences.DoubleClick.miniWindow.rawValue)
                Text("Extract right away").tag(Preferences.DoubleClick.extract.rawValue)
            }
            .pickerStyle(.radioGroup)

            LabeledContent("After extracting, the archive:") {
                Picker("After extracting, the archive:", selection: $afterExtract) {
                    Text("Keep it").tag(Preferences.AfterExtract.keep.rawValue)
                    Text("Move it to the Trash").tag(Preferences.AfterExtract.trash.rawValue)
                }
                .labelsHidden()
                .fixedSize()
                Spacer(minLength: 0)
            }

            LabeledContent("Extract to:") {
            Picker("Extract to:", selection: destinationBinding) {
                Text("Next to the archive").tag(Preferences.Destination.besideArchive.rawValue)
                if !customFolder.isEmpty {
                    Label {
                        Text((customFolder as NSString).lastPathComponent)
                    } icon: {
                        Image(nsImage: Icons.forFile(URL(fileURLWithPath: customFolder)))
                    }
                    .tag(Preferences.Destination.custom.rawValue)
                }
                Divider()
                Text("Other Location…").tag(Self.chooseTag)
            }
            .labelsHidden()
            .fixedSize()
            Spacer(minLength: 0)
            }
        }
        .formStyle(.columns)
        .padding(EdgeInsets(top: 20, leading: 28, bottom: 24, trailing: 28))
        .frame(width: 420)
        .navigationTitle("General")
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
        p.prompt = String(localized: "Choose")
        if p.runModal() == .OK, let url = p.url {
            customFolder = url.path
            destination = Preferences.Destination.custom.rawValue
        }
    }
}
