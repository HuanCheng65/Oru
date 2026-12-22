import AppKit
import SwiftUI

/// The window a disk image's maker designed, drawn as Finder would (see
/// `DiskLayout`): icons are chosen, opened and dragged out as in the other
/// views, and an app dropped on the image's link to 应用程序 is installed.
struct LayoutView: View {
    @ObservedObject var session: ArchiveSession
    let layout: DiskLayout

    /// Shown at its own size, smaller only where that would not fit a small screen.
    static func shownSize(_ layout: DiskLayout) -> CGSize {
        let scale = scale(layout)
        return CGSize(width: layout.size.width * scale, height: layout.size.height * scale)
    }

    private static func scale(_ layout: DiskLayout) -> CGFloat {
        min(1, 900 / layout.size.width, 600 / layout.size.height)
    }

    var body: some View {
        let shown = Self.shownSize(layout)
        ZStack(alignment: .topLeading) {
            background
                .onTapGesture { session.selection = [] }
            ForEach(layout.items) { item in
                // Placed by the maker, so always one of the image's own files;
                // one the engine leaves out is not shown in any view.
                if let node = session.current?.tree.node(at: item.name) {
                    LayoutIcon(session: session, layout: layout, item: item, node: node)
                        .position(x: item.center.x + (layout.labelsBeside ? LayoutIcon.width / 2 - layout.iconSize / 2 : 0), y: item.center.y)
                }
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .clipped()
        .scaleEffect(Self.scale(layout), anchor: .topLeading)
        .frame(width: shown.width, height: shown.height, alignment: .topLeading)
    }

    private var background: some View {
        ZStack(alignment: .topLeading) {
            Color(nsColor: layout.color ?? (layout.background == nil ? .textBackgroundColor : .white))
            if let picture = layout.background { Image(nsImage: picture) }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .accessibilityHidden(true)
    }
}

private struct LayoutIcon: View {
    @ObservedObject var session: ArchiveSession
    let layout: DiskLayout
    let item: DiskLayout.Item
    let node: Node
    @State private var targeted = false

    /// Room for the icon and its name, as wide as Finder gives names.
    static let width: CGFloat = 160

    var body: some View {
        let selected = session.selection.contains(node.path)
        Image(nsImage: item.icon)
            .resizable()
            .interpolation(.high)
            .frame(width: layout.iconSize, height: layout.iconSize)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(selected || targeted ? 0.14 : 0))
                .padding(-4))
            .overlay(alignment: layout.labelsBeside ? .leading : .top) {
                name(selected)
                    .offset(x: layout.labelsBeside ? layout.iconSize + 6 : 0, y: layout.labelsBeside ? 0 : layout.iconSize + 4)
            }
            .contentShape(Rectangle())
            .onTapGesture { click() }
            .dragsOut(node, in: session)
            .modifier(InstallDrop(session: session, active: installsHere, targeted: $targeted))
            .frame(width: layout.labelsBeside ? Self.width : nil, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text(verbatim: item.label))
            .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }

    private func name(_ selected: Bool) -> some View {
        Text(verbatim: item.label)
            .font(.system(size: layout.textSize))
            .lineLimit(2)
            .truncationMode(.middle)
            .multilineTextAlignment(layout.labelsBeside ? .leading : .center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
            .background(RoundedRectangle(cornerRadius: 4).fill(selected ? Color.accentColor : .clear))
            // Black on a background of the maker's own, light or dark, as Finder has it.
            .foregroundStyle(selected ? Color.white : layout.background == nil && layout.color == nil ? Color.primary : .black)
            .frame(width: Self.width, alignment: layout.labelsBeside ? .leading : .center)
    }

    /// The image's link to the folder apps go in.
    private var installsHere: Bool {
        guard node.link, let volume = session.current?.disk?.image?.volume else { return false }
        let target = try? FileManager.default.destinationOfSymbolicLink(atPath: volume.appendingPathComponent(item.name).path)
        return target.map { ($0 as NSString).standardizingPath } == "/Applications"
    }

    /// As in Finder: a click selects, a double click opens.
    private func click() {
        let event = NSApp.currentEvent
        if (event?.clickCount ?? 1) >= 2 {
            if installsHere { NSWorkspace.shared.open(DiskApp.folder) } else { session.open(node) }
            return
        }
        if event?.modifierFlags.contains(.command) == true {
            session.selection.formSymmetricDifference([node.path])
        } else {
            session.selection = [node.path]
            session.anchor = node.path
        }
        session.cursor = node.path
    }
}

/// The app dragged onto the link to 应用程序 is installed, as 安装 does it.
private struct InstallDrop: ViewModifier {
    let session: ArchiveSession
    let active: Bool
    @Binding var targeted: Bool

    func body(content: Content) -> some View {
        if active {
            content.onDrop(of: [.fileURL], delegate: Delegate(session: session, targeted: $targeted))
        } else {
            content
        }
    }

    private struct Delegate: DropDelegate {
        let session: ArchiveSession
        @Binding var targeted: Bool

        private var dragged: DiskApp? {
            guard let paths = DragFiles.paths(from: session), paths.count == 1 else { return nil }
            return session.current?.disk?.apps.first { $0.url.lastPathComponent == paths[0] }
        }

        func validateDrop(info: DropInfo) -> Bool { dragged != nil }
        func dropEntered(info: DropInfo) { targeted = dragged != nil }
        func dropExited(info: DropInfo) { targeted = false }
        func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: dragged == nil ? .forbidden : .copy) }

        func performDrop(info: DropInfo) -> Bool {
            targeted = false
            guard let app = dragged else { return false }
            session.selection = [app.url.lastPathComponent]
            session.install()
            return true
        }
    }
}

/// What to know before installing: what is replaced, or what is wrong.
struct InstallNote: View {
    @ObservedObject var session: ArchiveSession
    /// Only a warning, where there is no room for the rest.
    var warningsOnly = false

    var body: some View {
        // Always one view, so the signature is read whatever it says so far.
        Group {
            if let text { Text(text).foregroundStyle(isWarning ? AnyShapeStyle(Color.red) : AnyShapeStyle(.secondary)) }
        }
        .font(.system(size: 12))
        .fixedSize(horizontal: false, vertical: true)
    }

    private var isWarning: Bool { session.installSignature == .invalid }

    private var text: String? {
        if let app = session.installable {
            if isWarning { return String(localized: "The signature of \(Format.quoted(app.name)) isn’t valid. It may have been altered.") }
            if warningsOnly { return nil }
            if let old = app.installed { return replaces(old) }
            if session.installSignature == .unsigned, session.isDownloaded {
                return String(localized: "macOS will ask you to confirm the first time you open it.")
            }
            return nil
        }
        if warningsOnly { return nil }
        if let app = session.archivedApp { return DiskApp.installed(app.name).map(replaces) }
        // With versions to choose from, the choice says which are installed.
        let fonts = session.mayChooseFonts ? 0 : session.installableFonts.filter { FontInstall.isInstalled($0.name) }.count
        if fonts > 0 { return String(localized: "Replaces \(fonts) installed fonts") }
        if session.installerPackage != nil { return String(localized: "Needs the system’s Installer.") }
        return nil
    }

    private func replaces(_ old: DiskApp) -> String {
        guard let version = old.version else { return String(localized: "Replaces \(Format.quoted(old.name)) in Applications") }
        return String(localized: "Replaces version \(version) in Applications")
    }
}

/// 安装, 仍要安装, 安装字体 or 用“安装器”打开, for what the archive or image holds.
struct InstallButton: View {
    @ObservedObject var session: ArchiveSession

    var body: some View {
        if session.installerPackage != nil {
            Button("Open with Installer") { session.openInstallerPackage() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
        } else if session.offersInstall {
            if session.installSignature == .invalid {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([session.archiveURL]) }
                Button("Install Anyway") { session.install() }
            } else {
                Button(session.installableFonts.isEmpty ? "Install" : session.mayChooseFonts ? "Install Fonts…" : "Install Fonts") { session.install() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

extension ArchiveSession {
    /// 安装 or its like is offered.
    var offersInstall: Bool {
        installable != nil || archivedApp != nil || installerPackage != nil || uninstallable != nil || !installableFonts.isEmpty
    }

    /// What is known of the signature of the app 安装 installs.
    var installSignature: CodeSignature? { installable.flatMap { signatures[$0.url] } }

    /// It came from elsewhere, so macOS checks what is in it before first use.
    var isDownloaded: Bool { getxattr(archiveURL.path, "com.apple.quarantine", nil, 0, 0, 0) >= 0 }
}

/// A disk image's license, before it opens.
struct LicenseView: View {
    let name: String
    let license: DiskLicense

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Circle()
                    .fill(Color.primary.opacity(0.06))
                    .frame(width: 36, height: 36)
                    .overlay(Image(systemName: "doc.text").font(.system(size: 15, weight: .medium)))
                VStack(alignment: .leading, spacing: 4) {
                    Text("License agreement for \(Format.quoted(name))")
                        .font(.system(size: 15, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Text("You need to agree to it to open the disk image.")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            }
            LicenseText(text: license.text)
                .frame(height: 220)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
        }
        .padding(EdgeInsets(top: 18, leading: 22, bottom: 16, trailing: 22))
    }
}

/// Long and maybe styled text: a text view scrolls it, selects it and
/// reads it aloud as the system does.
private struct LicenseText: NSViewRepresentable {
    let text: NSAttributedString

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { preconditionFailure("a scrollable text view without its text view") }
        view.isEditable = false
        view.textContainerInset = NSSize(width: 8, height: 8)
        let shown = NSMutableAttributedString(attributedString: text)
        let all = NSRange(location: 0, length: shown.length)
        // Plain text comes without a font; every text takes the window's
        // color, as styled ones are written for a white page.
        shown.enumerateAttribute(.font, in: all) { font, range, _ in
            if font == nil { shown.addAttribute(.font, value: NSFont.systemFont(ofSize: 12), range: range) }
        }
        shown.addAttribute(.foregroundColor, value: NSColor.textColor, range: all)
        view.textStorage?.setAttributedString(shown)
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {}
}

/// The end of an install.
struct InstalledView: View {
    let app: DiskApp
    /// The image ejected, by name; nil when it was left as it was.
    let ejected: String?

    var body: some View {
        VStack(spacing: 6) {
            Image(nsImage: Icons.forFile(app.url))
                .resizable()
                .frame(width: 84, height: 84)
                .padding(.bottom, 6)
                .accessibilityHidden(true)
            Text("Installed \(app.name)")
                .font(.system(size: 15, weight: .semibold))
            if let ejected {
                Text("\(Format.quoted(ejected)) has been ejected.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(EdgeInsets(top: 26, leading: 24, bottom: 18, trailing: 24))
        .frame(maxWidth: .infinity)
    }
}
