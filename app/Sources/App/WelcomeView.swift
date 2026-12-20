import AppKit
import FinderSync
import SwiftUI

/// What the app shows when opened without a file (prototype
/// Welcome.dc.html): a place to drop files, and, while anything is left to
/// set up, how archives open in Oru and its Finder extensions.
struct WelcomeView: View {
    /// Files dropped or chosen here; the window closes once they are handed on.
    let open: ([URL]) -> Void
    let showOpenPanel: () -> Void
    let showCompressPanel: () -> Void
    let showFormatSettings: () -> Void

    @StateObject private var setup = SetupStatus()
    /// Whether the setup list is shown: decided when the window opens, so
    /// finishing the last step does not make it vanish under the pointer.
    @State private var showsSetup: Bool?
    @State private var targeted = false

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 64, height: 64)
                    .accessibilityHidden(true)
                Text(verbatim: "Oru")
                    .font(.system(size: 20, weight: .semibold))
            }
            VStack(spacing: 12) {
                dropZone
                HStack(spacing: 8) {
                    Button("Open…", action: showOpenPanel)
                    Button("Compress…", action: showCompressPanel)
                }
                .controlSize(.large)
            }
            if showsSetup == true {
                setupList
            }
        }
        .padding(EdgeInsets(top: 0, leading: 24, bottom: 24, trailing: 24))
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            await setup.reload()
            if showsSetup == nil { showsSetup = !setup.isComplete || Self.forcesSetup }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await setup.reload() }
        }
    }

    /// Debug only: PZ_SHOW_SETUP=1 shows the list on a Mac already set up.
    private static var forcesSetup: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["PZ_SHOW_SETUP"] == "1"
        #else
        false
        #endif
    }

    private var dropZone: some View {
        VStack(spacing: 8) {
            Image(systemName: "arrow.down.to.line")
                .font(.system(size: 24, weight: .regular))
                .foregroundStyle(targeted ? Color.accentColor : .secondary)
            Text("Drop archives to extract, or files and folders to compress")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .frame(height: 132)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(targeted ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.03)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(targeted ? Color.accentColor : Color.primary.opacity(0.18),
                          style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])))
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            open(files)
            return true
        } isTargeted: { targeted = $0 }
    }

    private var setupList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Settings")
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                row(symbol: "shippingbox", title: String(localized: "Open archives in Oru when double-clicked"),
                    status: setup.formats.map { $0 == 0 ? String(localized: "Not set up") : String(localized: "\($0) formats") },
                    done: (setup.formats ?? 0) > 0) {
                    Button("Choose Formats…", action: showFormatSettings)
                }
                Divider().padding(.leading, 50)
                switch setup.extensions {
                case .failure(let e):
                    // The cause is technical: it goes in the tooltip, not the row.
                    row(symbol: "exclamationmark.triangle", title: String(localized: "Can’t read the state of Oru’s extensions"),
                        status: "", done: false) { EmptyView() }
                        .help(String(describing: e))
                case let s:
                    let status = try? s?.get()
                    row(symbol: "contextualmenu.and.cursorarrow", title: String(localized: "Finder right-click menu"),
                        status: status.map { $0.finderMenuOn ? String(localized: "On") : String(localized: "Off") },
                        done: status?.finderMenuOn == true) {
                        systemSettingsButton(String(localized: "Open System Settings…"))
                    }
                    Divider().padding(.leading, 50)
                    row(symbol: "eye", title: String(localized: "Quick Look"),
                        status: status.map(quickLookStatus),
                        done: status.map { $0.quickLookOn && $0.otherArchivePreviews.isEmpty } == true) {
                        systemSettingsButton(status?.quickLookOn == true ? String(localized: "Change…") : String(localized: "Open System Settings…"))
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
        }
    }

    private func quickLookStatus(_ s: ExtensionStatus) -> String {
        guard s.quickLookOn else { return String(localized: "Off") }
        guard !s.otherArchivePreviews.isEmpty else { return String(localized: "On") }
        return String(localized: "\(s.otherArchivePreviews.formatted(.list(type: .and))) also preview archives")
    }

    private func systemSettingsButton(_ title: String) -> some View {
        Button(title) { FIFinderSyncController.showExtensionManagementInterface() }
    }

    /// `status` nil: still being read.
    private func row<Action: View>(symbol: String, title: String, status: String?, done: Bool,
                                   @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 28, height: 28)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.accentColor.opacity(0.12)))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13))
                if let status, !status.isEmpty {
                    Text(status).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if status == nil {
                ProgressView().controlSize(.small)
            } else if done {
                Image(systemName: "checkmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.green)
                    .padding(.trailing, 4)
                    .accessibilityLabel(Text("Done"))
            } else {
                action().controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 52)
    }
}

/// The state the welcome window's setup list shows, read again whenever
/// the app comes back from System Settings.
@MainActor
final class SetupStatus: ObservableObject {
    /// Formats whose every type opens in Oru; nil until read.
    @Published private(set) var formats: Int?
    @Published private(set) var extensions: Result<ExtensionStatus, Error>?

    var isComplete: Bool {
        guard let formats, case .success(let s) = extensions else { return false }
        // Another app's archive preview may be kept on purpose: its row says
        // so, but it does not keep the list coming back.
        return formats > 0 && s.finderMenuOn && s.quickLookOn
    }

    func reload() async {
        formats = ArchiveFormats.all.filter { ArchiveFormats.handling($0).isOru }.count
        #if DEBUG
        // PZ_SETUP_PENDING=1: the formats step shows as not done, for checking its button.
        if ProcessInfo.processInfo.environment["PZ_SETUP_PENDING"] == "1" { formats = 0 }
        #endif
        extensions = await Task.detached { Result { try ExtensionStatus.read() } }.value
    }
}
