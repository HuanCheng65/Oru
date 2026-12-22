import AppKit
import FinderSync
import SwiftUI

/// The Settings window (prototype SettingsV2.dc.html): one tab per area,
/// so features to come (compression presets, disk images) add tabs.
struct SettingsView: View {
    @AppStorage("settingsTab") private var tab = "general"

    var body: some View {
        TabView(selection: $tab) {
            GeneralSettings()
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag("general")
            FormatSettings()
                .tabItem { Label("Formats", systemImage: "shippingbox") }
                .tag("formats")
            ExtractionSettings()
                .tabItem { Label("Extraction", systemImage: "archivebox") }
                .tag("extraction")
            CompressionSettings()
                .tabItem { Label("Compressing", systemImage: "archivebox.fill") }
                .tag("compression")
        }
        .frame(width: 560)
    }
}

/// Re-reads state the user may have changed in System Settings or Finder.
private let becameActive = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)

// MARK: - General

private struct GeneralSettings: View {
    @AppStorage(Preferences.doubleClickKey) private var doubleClick = Preferences.DoubleClick.miniWindow.rawValue
    @State private var status: Result<ExtensionStatus, Error>?
    @ObservedObject private var updates = Updates.shared

    var body: some View {
        Form {
            Section {
                Picker("When you double-click an archive", selection: $doubleClick) {
                    Text("Open the mini window").tag(Preferences.DoubleClick.miniWindow.rawValue)
                    Text("Extract right away").tag(Preferences.DoubleClick.extract.rawValue)
                }
            }
            Section {
                Toggle("Automatically check for updates", isOn: $updates.automatic)
            }
            Section {
                switch status {
                case nil:
                    ProgressView().controlSize(.small)
                case .failure(let e):
                    Text("Can’t read the state of Oru’s extensions. \(String(describing: e))")
                        .foregroundStyle(.secondary)
                case .success(let s):
                    LabeledContent("Right-click menu") {
                        onOff(s.finderMenuOn)
                    }
                    LabeledContent("Quick Look") {
                        onOff(s.quickLookOn)
                    }
                    if !s.otherArchivePreviews.isEmpty {
                        LabeledContent("Other archive previews") {
                            Text(s.otherArchivePreviews.formatted(.list(type: .and)))
                        }
                    }
                }
            } header: {
                Text("Finder")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    if case .success(let s) = status, !s.otherArchivePreviews.isEmpty {
                        Text("When several Quick Look extensions are on, the system uses only one of them.")
                            .foregroundStyle(.secondary)
                    }
                    if case .success(let s) = status, !s.finderMenuOn || !s.quickLookOn || !s.otherArchivePreviews.isEmpty {
                        Button("Open System Settings…") { FIFinderSyncController.showExtensionManagementInterface() }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(height: 250)
        .task { await reload() }
        .onReceive(becameActive) { _ in Task { await reload() } }
    }

    private func onOff(_ on: Bool) -> Text {
        Text(on ? String(localized: "On") : String(localized: "Off"))
    }

    private func reload() async {
        status = await Task.detached { Result { try ExtensionStatus.read() } }.value
    }
}

// MARK: - Formats

private struct FormatSettings: View {
    private struct Row: Identifiable {
        let format: ArchiveFormat
        let handling: ArchiveFormats.Handling
        var id: String { format.id }
    }

    @State private var rows: [Row] = []
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Table(rows) {
                TableColumn("Open in Oru") { row in
                    Toggle(isOn: Binding(get: { row.handling.isOru }, set: { on in change([row.format], to: on) })) {
                        Text(verbatim: row.format.name)
                    }
                        .labelsHidden()
                        .toggleStyle(.checkbox)
                        .disabled(busy || (row.handling.isOru && row.handling.cannotRelease))
                        .help(row.handling.cannotRelease ? String(localized: "No other app opens this format.") : "")
                        .frame(maxWidth: .infinity)
                }
                .width(90)
                TableColumn("Format") { row in Text(verbatim: row.format.name) }
                TableColumn("Extensions") { row in
                    Text(row.format.extensions.map { "." + $0 }.joined(separator: " "))
                        .foregroundStyle(.secondary)
                }
                TableColumn("Opens With") { row in
                    // A row Oru wholly holds is already shown by its checkbox.
                    Text(row.handling.isOru ? "" : row.handling.apps.formatted(.list(type: .and)))
                        .foregroundStyle(.secondary)
                }
            }
            .tableStyle(.bordered(alternatesRowBackgrounds: false))
            .frame(height: 250)
            Text("macOS asks you to confirm each file type that changes.")
                .foregroundStyle(.secondary)
            HStack {
                Button("Select All") { change(rows.filter { !$0.handling.isOru }.map(\.format), to: true) }
                Button("Deselect All") {
                    change(rows.filter { $0.handling.holdsAny && !$0.handling.cannotRelease }.map(\.format), to: false)
                }
            }
            .disabled(busy)
            if let failure {
                Text(failure)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(20)
        .onAppear(perform: reload)
        .onReceive(becameActive) { _ in reload() }
    }

    private func reload() {
        rows = ArchiveFormats.all.map { Row(format: $0, handling: ArchiveFormats.handling($0)) }
    }

    private func change(_ formats: [ArchiveFormat], to on: Bool) {
        busy = true
        failure = nil
        Task {
            for format in formats {
                do {
                    if on { try await ArchiveFormats.claim(format) } else { try await ArchiveFormats.release(format) }
                } catch where ArchiveFormats.isDeclined(error) {
                    // Keep in the system's confirmation: ask nothing more.
                    break
                } catch {
                    failure = String(localized: "Can’t change how \(format.name) files open. \(error.localizedDescription)")
                    break
                }
            }
            reload()
            busy = false
        }
    }
}

// MARK: - Extraction

private struct ExtractionSettings: View {
    @AppStorage(Preferences.afterExtractKey) private var afterExtract = Preferences.AfterExtract.keep.rawValue
    @AppStorage(Preferences.destinationKey) private var destination = Preferences.Destination.besideArchive.rawValue
    @AppStorage(Preferences.customFolderKey) private var customFolder = ""
    @State private var remembered: Result<Int, Error>?
    @State private var confirmingForget = false

    var body: some View {
        Form {
            Section {
                Picker("Extract to", selection: destinationBinding) {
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
                Picker("After extracting, the archive", selection: $afterExtract) {
                    Text("Keep it").tag(Preferences.AfterExtract.keep.rawValue)
                    Text("Move it to the Trash").tag(Preferences.AfterExtract.trash.rawValue)
                }
            }
            Section("Passwords") {
                LabeledContent("Remembered passwords") {
                    switch remembered {
                    case nil:
                        ProgressView().controlSize(.small)
                    case .failure(let e):
                        Text(String(describing: e))
                    case .success(0):
                        Text("None")
                    case .success(let n):
                        HStack {
                            Text("\(n) archives")
                            Button("Forget All…") { confirmingForget = true }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .frame(height: 230)
        .onAppear(perform: reload)
        .confirmationDialog("Forget all remembered passwords?", isPresented: $confirmingForget) {
            Button("Forget All", role: .destructive) {
                do {
                    try PasswordStore.forgetAll()
                    reload()
                } catch {
                    remembered = .failure(error)
                }
            }
        } message: {
            Text("You’ll need to enter them again the next time you open these archives.")
        }
    }

    private func reload() {
        remembered = Result { try PasswordStore.count() }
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

// MARK: - Compression

private struct CompressionSettings: View {
    @ObservedObject private var store = PresetStore.shared
    @State private var editing: CompressPreset?
    @State private var deleting: CompressPreset?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Form {
                Picker("Default preset", selection: $store.defaultID) {
                    ForEach(store.presets) { Text($0.name).tag($0.id) }
                }
            }
            .fixedSize()
            List {
                ForEach(store.presets) { row($0) }
                    .onMove { store.move(from: $0, to: $1) }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: false))
            .frame(height: 250)
        }
        .padding(20)
        .sheet(item: $editing) { p in
            PresetEditor(title: String(localized: "Edit Preset"), name: p.name, symbol: p.symbol) { name, symbol in
                store.change(p.id) {
                    $0.name = name
                    $0.symbol = symbol
                }
            }
        }
        .confirmationDialog(deleting.map { String(localized: "Delete the preset \(Format.quoted($0.name))?") } ?? "",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { p in
            Button("Delete", role: .destructive) { store.remove(p.id) }
        }
    }

    private func row(_ p: CompressPreset) -> some View {
        HStack(spacing: 10) {
            Image(systemName: p.symbol).foregroundStyle(.secondary).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(p.name)
                Text(p.summary).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if !p.isBuiltIn {
                Button("Edit…") { editing = p }
                Button("Delete…") { deleting = p }
            }
        }
        .padding(.vertical, 4)
    }
}
