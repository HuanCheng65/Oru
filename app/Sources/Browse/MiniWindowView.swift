import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Layout constants from the prototype (Main.dc.html).
enum Metrics {
    static let width: CGFloat = 412
    static let rowHeight: CGFloat = 36
    static let maxVisibleRows: CGFloat = 8.5
    static let corner: CGFloat = 8
}

extension Color {
    /// Warning banner text and fill, adapted to light and dark appearance.
    static let bannerText = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 1.0, green: 0.78, blue: 0.45, alpha: 1)
            : NSColor(srgbRed: 0.48, green: 0.26, blue: 0.0, alpha: 1)
    })
    static let bannerFill = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 1.0, green: 0.62, blue: 0.1, alpha: 0.16)
            : NSColor(srgbRed: 1.0, green: 0.957, blue: 0.878, alpha: 1)
    })
}

struct MiniWindowView: View {
    @ObservedObject var session: ArchiveSession
    /// Shown as a card on the workspace window, for what the mini window
    /// shows in place of its list (password, progress, conflict, problem):
    /// the workspace has the list and its own view controls.
    var inSheet = false

    /// Which of the files extracted are newer, where the dates tell.
    private static func ages(_ clashes: [Merge.Clash]) -> String? {
        let newer = clashes.filter { $0.isNewer == true }.count
        let older = clashes.filter { $0.isNewer == false }.count
        switch (newer, older) {
        case (0, 0): return nil
        case (_, 0) where newer == clashes.count: return String(localized: "Those in the archive are newer.")
        case (0, _) where older == clashes.count: return String(localized: "Those in the archive are older.")
        default: return String(localized: "In the archive, \(newer) are newer and \(older) are older.")
        }
    }

    /// What 找回文件 could not get back.
    private static func lostText(_ lost: [String], stopped: Bool, unsure: Bool, nameless: Bool) -> String {
        let missing = if nameless {
            String(localized: "Only pictures and PDFs can be recovered from this archive, without their names.")
        } else if !stopped {
            String(localized: "\(lost.count) files couldn’t be recovered.")
        } else if lost.isEmpty {
            String(localized: "The files after these couldn’t be recovered.")
        } else if lost.count > 1 {
            String(localized: "These files and any after them couldn’t be recovered.")
        } else {
            String(localized: "This file and any after it couldn’t be recovered.")
        }
        guard unsure else { return missing }
        return missing + "\n" + String(localized: "Some of the recovered files may be damaged.")
    }

    var body: some View {
        VStack(spacing: 0) {
            // An error's title already names the archive, and so on: no header above those.
            if !standsAlone { Header(session: session, inSheet: inSheet) }
            content
            Divider().opacity(0.6)
            Footer(session: session)
        }
        .frame(width: width)
        .background(.background)
    }

    /// Wide enough for a disk image's own window, shown at its size.
    private var width: CGFloat {
        guard !inSheet, session.shownMode == .layout, let layout = session.current?.disk?.layout else { return Metrics.width }
        return max(Metrics.width, LayoutView.shownSize(layout).width)
    }

    private var standsAlone: Bool {
        switch session.phase {
        case .problem, .license, .installed, .installedFonts, .tested, .extractedPartly, .choosingFonts, .merging, .mergeClash, .salvaging, .salvaged: return true
        default: return false
        }
    }

    @ViewBuilder private var content: some View {
        switch session.phase {
        case .loading:
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, minHeight: 96)
        case .password(let wrong):
            PasswordView(session: session, wrong: wrong)
        case .conflict(let name):
            MessageView(symbol: "doc.on.doc", tint: .secondary,
                        title: String(localized: "\(Format.quoted(name)) already exists"), message: nil, detail: nil)
        case .merging:
            MessageView(symbol: "arrow.triangle.merge", tint: .secondary, title: String(localized: "Merging…"), message: nil, detail: nil)
        case .mergeClash(let clashes):
            VStack(alignment: .leading, spacing: 0) {
                MessageView(symbol: "doc.on.doc", tint: .secondary,
                            title: String(localized: "\(clashes.count) files differ from the ones already there"),
                            message: Self.ages(clashes), detail: nil)
                DamagedFiles(paths: clashes.map(\.path))
            }
        case .problem(let p):
            MessageView(symbol: "exclamationmark", tint: .orange,
                        title: p.title, message: p.waitingMessage ?? p.message, detail: p.detail)
        case .tested(let result, let name):
            TestedView(result: result, name: name)
        case .extractedPartly(let result, let name):
            VStack(alignment: .leading, spacing: 0) {
                MessageView(symbol: "exclamationmark", tint: .orange,
                            title: String(localized: "\(Format.quoted(name)) is damaged"),
                            message: ArchiveSession.damageText(result), detail: nil)
                if !result.damaged.isEmpty { DamagedFiles(paths: result.damaged) }
            }
        case .lowSpace(let free, _):
            MessageView(symbol: "externaldrive.badge.exclamationmark", tint: .orange,
                        title: String(localized: "Your disk is almost full"),
                        message: String(localized: "The full size of \(Format.quoted(session.displayName)) isn’t known, and only \(Format.size(free)) is left on the disk."),
                        detail: nil)
        case .caseCollision(let names):
            MessageView(symbol: "doc.on.doc", tint: .secondary,
                        title: String(localized: "Duplicate file names"),
                        message: String(localized: "These names are the same or differ only in case, so they can’t share a folder. Extracting adds a number to one of them."),
                        detail: names)
        case .license(let license):
            LicenseView(name: session.licenseName, license: license)
        case .appRunning(let app):
            MessageView(symbol: "macwindow", tint: .secondary,
                        title: String(localized: "\(app.name) is running"),
                        message: app.running == .current
                            ? String(localized: "It quits, installs the new version and opens again.")
                            : String(localized: "It has to quit before the new version is installed. Unsaved changes may be lost."), detail: nil)
        case .installDenied(let app):
            MessageView(symbol: "lock", tint: .secondary,
                        title: String(localized: "macOS doesn’t allow Oru to replace \(Format.quoted(app.name))"),
                        message: String(localized: "Allow Oru in System Settings › Privacy & Security › App Management, then install again."), detail: nil)
        case .installed(let app, let ejected):
            InstalledView(app: app, ejected: ejected ? session.current?.title : nil)
        case .installedFonts(let n):
            MessageView(symbol: "checkmark", tint: .secondary,
                        title: String(localized: "Installed \(n) fonts"), message: nil, detail: nil)
        case .salvaging:
            MessageView(symbol: "magnifyingglass", tint: .secondary, title: String(localized: "Looking for files…"), message: nil, detail: nil)
        case .salvaged(let found, let lost, let stopped, let unsure, let nameless):
            VStack(alignment: .leading, spacing: 0) {
                MessageView(symbol: unsure ? "exclamationmark" : "checkmark", tint: unsure ? .orange : .secondary,
                            title: String(localized: "Recovered \(found) files"),
                            message: Self.lostText(lost, stopped: stopped, unsure: unsure, nameless: nameless), detail: nil)
                if !lost.isEmpty { DamagedFiles(paths: lost) }
            }
        case .choosingFonts(let versions, let chosen):
            VStack(alignment: .leading, spacing: 0) {
                MessageView(symbol: "doc.on.doc", tint: .secondary,
                            title: String(localized: "Choose the version to install"),
                            message: String(localized: "\(Format.quoted(session.displayName)) holds the same fonts in several versions."), detail: nil)
                FontVersions(versions: versions, chosen: chosen) { session.chooseFontVersion($0) }
            }
        case .ejectBusy(let app, let holder):
            MessageView(symbol: "eject", tint: .secondary,
                        title: String(localized: "Can’t eject \(Format.quoted(session.current?.title ?? session.displayName))"),
                        message: holder.map {
                            String(localized: "\(app.name) is installed. \(Format.quoted($0)) is using a file on the disk image; quit it, then eject again.")
                        } ?? String(localized: "\(app.name) is installed. Something is still using a file on the disk image."),
                        detail: nil)
        case .browsing, .extracting, .saving, .testing, .installing:
            if !inSheet { Browser(session: session) }
        }
    }
}

// MARK: - Header

private struct Header: View {
    @ObservedObject var session: ArchiveSession
    let inSheet: Bool
    @State private var showingEncoding = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.accentColor.opacity(0.12))
                    .frame(width: 32, height: 32)
                    .overlay(Image(systemName: "shippingbox")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Color.accentColor))
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(session.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if let size = session.contentSize {
                    Text(Format.size(size))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .fixedSize()
                }
                if showsBrowserControls {
                    ViewModePicker(session: session)
                    if let expand = session.onExpand {
                        Button(action: expand) {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 13, weight: .medium))
                                .frame(width: 28, height: 28)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Open in Full Window")
                        .accessibilityLabel("Open in Full Window")
                    }
                }
            }
            .padding(EdgeInsets(top: 14, leading: 16, bottom: 10, trailing: 12))
            // Without the banner, 更改编码… (显示 menu) opens the menu here.
            .popover(isPresented: $showingEncoding, arrowEdge: .bottom) {
                if let enc = session.encoding {
                    EncodingMenu(info: enc) { id in
                        showingEncoding = false
                        session.setEncoding(id)
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .showEncodingMenu)) { n in
                let mine = n.object == nil || n.object as AnyObject === session
                if mine, session.canChangeEncoding, session.encoding?.unsure == false { showingEncoding = true }
            }

            if showsBrowserControls && !session.isAtRoot {
                PathBar(session: session)
            }
            if showsBrowserControls, let enc = session.encoding, enc.unsure {
                EncodingBanner(session: session, info: enc)
            }
            if showsBrowserControls, let l = session.current, !l.tree.disguised.isEmpty {
                DisguiseBanner(files: l.tree.disguised) { session.showDisguised() }
            }
        }
    }

    private var showsBrowserControls: Bool {
        if inSheet { return false }
        switch session.phase {
        case .browsing, .extracting, .saving, .testing, .installing: return session.current != nil
        default: return false
        }
    }
}

private struct ViewModePicker: View {
    @ObservedObject var session: ArchiveSession

    var body: some View {
        HStack(spacing: 0) {
            segment(.list, symbol: "list.bullet", label: "List")
            segment(.icons, symbol: "square.grid.2x2", label: "Icons")
            if session.viewModes.contains(.layout) { segment(.layout, symbol: ArchiveSession.ViewMode.layoutSymbol, label: "Layout") }
        }
        .padding(2)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
    }

    private func segment(_ mode: ArchiveSession.ViewMode, symbol: String, label: LocalizedStringKey) -> some View {
        let on = session.shownMode.inMiniWindow == mode
        return Button {
            session.setViewMode(mode)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 28, height: 22)
                .background(Capsule().fill(on ? Color(nsColor: .controlBackgroundColor) : .clear)
                    .shadow(color: .black.opacity(on ? 0.15 : 0), radius: 1, y: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(on ? .primary : .secondary)
        .accessibilityLabel(label)
        .help(label)
    }
}

private struct PathBar: View {
    @ObservedObject var session: ArchiveSession

    var body: some View {
        let crumbs = session.crumbs
        HStack(spacing: 4) {
            ForEach(Array(crumbs.enumerated()), id: \.offset) { i, c in
                if i > 0 {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                if i == crumbs.count - 1 {
                    Text(c.title).foregroundStyle(.primary)
                } else {
                    Button(c.title) { session.go(to: c) }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 12))
        .lineLimit(1)
        .padding(.horizontal, 16)
        .padding(.bottom, 6)
    }
}

// MARK: - Encoding

struct EncodingBanner: View {
    @ObservedObject var session: ArchiveSession
    let info: EncodingInfo
    @State private var showing = false

    var body: some View {
        HStack(spacing: 8) {
            Text("File names may be garbled")
                .font(.system(size: 12))
            Spacer()
            Button("Change Encoding…") { showing = true }
                .disabled(!session.canChangeEncoding)
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(Capsule().fill(Color.bannerText.opacity(0.12)))
                .popover(isPresented: $showing, arrowEdge: .bottom) {
                    EncodingMenu(info: info) { id in
                        showing = false
                        session.setEncoding(id)
                    }
                }
        }
        .foregroundStyle(Color.bannerText)
        .onReceive(NotificationCenter.default.publisher(for: .showEncodingMenu)) { n in
            if n.object == nil || n.object as AnyObject === session, session.canChangeEncoding { showing = true }
        }
        .padding(EdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 6))
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.bannerFill))
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }
}

/// Files in the archive pass for another kind.
struct DisguiseBanner: View {
    let files: [Node]
    let show: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: text)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(text)
            Spacer()
            Button("Show", action: show)
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(Capsule().fill(Color.bannerText.opacity(0.12)))
        }
        .foregroundStyle(Color.bannerText)
        .padding(EdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 6))
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.bannerFill))
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    private var text: String {
        if files.count == 1, let d = Disguise(name: files[0].name, isDir: files[0].isDir) {
            return String(localized: "\(Format.quoted(d.name)) is a \(d.ext) file, not \(d.seems)")
        }
        return String(localized: "\(files.count) files aren’t the type they appear to be")
    }
}

/// Each encoding shows how a file name from this archive reads in it.
struct EncodingMenu: View {
    let info: EncodingInfo
    let pick: (String) -> Void
    @State private var showAll = false

    private static let primary = ["gbk", "big5", "shift_jis"]

    var body: some View {
        let shown = showAll ? info.choices : info.choices.filter {
            Self.primary.contains($0.id) || $0.id == info.current
        }
        VStack(alignment: .leading, spacing: 2) {
            ForEach(shown) { c in
                EncodingRow(choice: c, current: c.id == info.current) { pick(c.id) }
            }
            if !showAll {
                Divider().padding(.horizontal, 8).padding(.vertical, 3)
                Button {
                    showAll = true
                } label: {
                    Text("Other Encoding…")
                        .font(.system(size: 13))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, 32)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(MenuRowStyle())
            }
        }
        .padding(6)
        .frame(width: 260)
        // The popover sits inside the banner's view tree; don't inherit its tint.
        // (`.primary` is relative to the inherited style, so name the color.)
        .foregroundStyle(Color.primary)
    }
}

private struct EncodingRow: View {
    let choice: EncodingChoice
    let current: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .opacity(current ? 1 : 0)
                    .frame(width: 14)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(choice.localizedLabel).font(.system(size: 13))
                    Text(choice.sample)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(MenuRowStyle())
    }
}

/// Row highlight on hover, as in a menu.
struct MenuRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        MenuRow(configuration: configuration)
    }

    private struct MenuRow: View {
        let configuration: ButtonStyleConfiguration
        @State private var hover = false

        var body: some View {
            configuration.label
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.accentColor.opacity(hover || configuration.isPressed ? 0.12 : 0)))
                .onHover { hover = $0 }
        }
    }
}

// MARK: - Browser

private struct Browser: View {
    @ObservedObject var session: ArchiveSession

    var body: some View {
        let items = session.items
        let mode = session.shownMode.inMiniWindow
        let lines = mode == .list ? session.listRows : []
        let rows = CGFloat(max(mode == .list ? lines.count : items.count, 1))
        ScrollViewReader { proxy in
        Group {
            if mode == .layout, let layout = session.current?.disk?.layout {
                LayoutView(session: session, layout: layout)
                    .frame(maxWidth: .infinity)
            } else if mode == .list {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(lines) { line in
                            ListRow(session: session, node: line.node, depth: line.depth)
                        }
                    }
                    .padding(EdgeInsets(top: 2, leading: 6, bottom: 8, trailing: 6))
                }
                .frame(height: min(rows, Metrics.maxVisibleRows) * (Metrics.rowHeight + 2) + 10)
            } else {
                let tileRows = ceil(rows / 4)
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 4), spacing: 4) {
                        ForEach(items) { node in
                            IconTile(session: session, node: node)
                        }
                    }
                    .padding(EdgeInsets(top: 4, leading: 10, bottom: 10, trailing: 10))
                }
                .frame(height: min(tileRows, 3.5) * 92 + 14)
            }
        }
        .onChange(of: session.cursor) { _, cursor in
            // Arrow keys keep the row they reach in view.
            if let cursor { proxy.scrollTo(cursor) }
        }
        }
        .scrollIndicators(.automatic)
        .disabled(isExtracting)
        .opacity(isExtracting ? 0.55 : 1)
        .animation(.easeOut(duration: 0.15), value: isExtracting)
        .background(Color.clear.contentShape(Rectangle()).onTapGesture { session.selection = [] })
        // Editing is the workspace's: files dropped here open it and are
        // added there.
        .onDrop(of: [.fileURL], delegate: AddDrop(session: session, folder: nil) { [session] urls in
            guard let expand = session.onExpand else { return }
            session.pendingAdd = (urls, session.current?.folder ?? "")
            expand()
        })
    }

    private var isExtracting: Bool {
        switch session.phase {
        case .extracting, .saving, .testing, .lowSpace, .installing: return true
        default: return false
        }
    }
}

/// Click handling shared by rows and tiles: folders and archives open on a
/// single click (as in the prototype), files select; a double click opens.
@MainActor
private func click(_ node: Node, in session: ArchiveSession) {
    let event = NSApp.currentEvent
    let count = event?.clickCount ?? 1
    // A double click counts only when both clicks hit the same row: the first
    // click on a folder already opened it, so the second lands on a row of
    // the new listing and must not act on it.
    let sameRow = session.lastClicked == node.path
    session.lastClicked = node.path
    if count >= 2 && !sameRow { return }
    if node.isDir || node.isArchive {
        if count == 1 { session.open(node) }
        return
    }
    if count == 2 {
        session.open(node)
        return
    }
    session.click(node, in: session.visibleNodes, flags: event?.modifierFlags ?? [])
}

@MainActor
private func meta(_ node: Node, _ session: ArchiveSession) -> String {
    if node.link { return String(localized: "Alias", comment: "A symbolic link in an archive, in place of its size") }
    if node.isDir {
        return Format.items(session.current?.tree.childCount(of: node.path) ?? 0)
    }
    // A size the archive does not record is left blank rather than guessed.
    return node.size.map(Format.size) ?? ""
}

private struct ListRow: View {
    @ObservedObject var session: ArchiveSession
    let node: Node
    let depth: Int
    @State private var hover = false

    var body: some View {
        let selected = session.selection.contains(node.path)
        HStack(spacing: 10) {
            disclosure
            Image(nsImage: session.icon(for: node))
                .resizable()
                .interpolation(.high)
                .frame(width: 18, height: 18)
            Text(node.name)
                .font(.system(size: 13))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Text(meta(node, session))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            // A nested archive opens on a click; a folder has its triangle.
            if node.isArchive {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.leading, 4 + CGFloat(depth) * 16)
        .padding(.trailing, 10)
        .frame(height: Metrics.rowHeight)
        .background(RoundedRectangle(cornerRadius: Metrics.corner, style: .continuous)
            .fill(selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(hover ? 0.05 : 0)))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { click(node, in: session) }
        .dragsOut(node, in: session)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
    }
}

extension ListRow {
    /// A folder's triangle opens it in place (Option: everything inside
    /// too); the rest of the row still enters it. Search results are
    /// listed flat, without triangles.
    @ViewBuilder private var disclosure: some View {
        if node.isDir && !session.isSearching {
            let open = session.isExpanded(node)
            // A gesture of its own, like the row's: it takes the click
            // before the row's tap, which would enter the folder.
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(open ? 90 : 0))
                .frame(width: 14, height: Metrics.rowHeight)
                .contentShape(Rectangle())
                .onTapGesture {
                    let all = NSApp.currentEvent?.modifierFlags.contains(.option) == true
                    session.setExpanded(node, !open, all: all)
                }
                .accessibilityElement()
                .accessibilityLabel(open ? Text("Collapse") : Text("Expand"))
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { session.setExpanded(node, !open) }
        } else {
            Color.clear.frame(width: 14, height: 1)
        }
    }
}

private struct IconTile: View {
    @ObservedObject var session: ArchiveSession
    let node: Node
    @State private var hover = false

    var body: some View {
        let selected = session.selection.contains(node.path)
        VStack(spacing: 6) {
            EntryIcon(thumbnails: session.thumbnails, node: node, size: 44)
            Text(node.name)
                .font(.system(size: 11))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .truncationMode(.middle)
                .frame(height: 28, alignment: .top)
        }
        .padding(EdgeInsets(top: 8, leading: 4, bottom: 6, trailing: 4))
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(hover ? 0.05 : 0)))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { click(node, in: session) }
        .dragsOut(node, in: session)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Password

private struct PasswordView: View {
    @ObservedObject var session: ArchiveSession
    let wrong: Bool
    @State private var text = ""
    @AppStorage(Preferences.rememberInKey) private var rememberIn = Preferences.RememberIn.archive.rawValue
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 14) {
            Circle()
                .fill(Color.primary.opacity(0.06))
                .frame(width: 44, height: 44)
                .overlay(Image(systemName: "lock").font(.system(size: 18, weight: .medium)))
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .multilineTextAlignment(.center)
            SecureField("Password", text: $text)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($focused)
                .onSubmit(submit)
                .labelsHidden()
            // Remembered for the opened file only, not for an archive inside it.
            if session.canRememberPassword {
                HStack(spacing: 8) {
                    Toggle("Remember password", isOn: $session.rememberPassword)
                        .toggleStyle(.checkbox)
                    Spacer()
                    if session.rememberPassword {
                        Picker("Remember password", selection: $rememberIn) {
                            Text("For This Archive").tag(Preferences.RememberIn.archive.rawValue)
                            Text("In Password Book").tag(Preferences.RememberIn.book.rawValue)
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
                // As tall without the menu, so checking the box moves nothing.
                .frame(height: 24)
            }
        }
        .padding(EdgeInsets(top: 22, leading: 32, bottom: 24, trailing: 32))
        .frame(maxWidth: .infinity)
        .onAppear { focused = true }
        .onChange(of: wrong) { text = ""; focused = true }
        // Only this window's button: another window may be asking for a password too.
        .onReceive(NotificationCenter.default.publisher(for: .submitPassword)) { n in
            if n.object as AnyObject === session { submit() }
        }
    }

    /// Saving a new password first needs the one the archive has now:
    /// said outright, since the new one was typed just before.
    private var title: String {
        if wrong { return String(localized: "Incorrect password") }
        let name = session.passwordName
        if session.asksForCurrentPassword {
            return String(localized: "Enter the current password for \(Format.quoted(name))")
        }
        return String(localized: "Enter the password for \(Format.quoted(name))")
    }

    private func submit() {
        guard !text.isEmpty else { return }
        session.submitPassword(text)
    }
}

extension Notification.Name {
    /// The footer's primary button asks the password field to submit.
    static let submitPassword = Notification.Name("Oru.submitPassword")
    /// Opens the encoding menu (menu command and debug snapshots).
    static let showEncodingMenu = Notification.Name("Oru.showEncodingMenu")
}

// MARK: - Message (problem / conflict)

private struct MessageView: View {
    let symbol: String
    let tint: Color
    let title: String
    let message: String?
    let detail: String?
    @State private var showDetail = false

    var body: some View {
        // A title alone centers on the icon; with more text, both align at the top.
        HStack(alignment: message == nil && detail == nil ? .center : .top, spacing: 14) {
            Circle()
                .fill(tint.opacity(0.14))
                .frame(width: 36, height: 36)
                .overlay(Image(systemName: symbol)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint))
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if let message {
                    Text(message)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let detail, !detail.isEmpty {
                    if showDetail {
                        Text(detail)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .lineLimit(8)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Button("Show Details") { showDetail = true }
                            .buttonStyle(.plain)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.accentColor)
                            .padding(.top, 2)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(EdgeInsets(top: 18, leading: 22, bottom: 20, trailing: 22))
    }
}

/// The versions of the fonts in a package: one of those that repeat each
/// other, and any of the rest.
private struct FontVersions: View {
    let versions: [FontInstall.Version]
    let chosen: Set<Int>
    let choose: (Int) -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(versions.indices, id: \.self) { i in
                    Button { choose(i) } label: { row(i) }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(chosen.contains(i) ? .isSelected : [])
                }
            }
        }
        .frame(height: CGFloat(min(versions.count, 8)) * Self.rowHeight)
        .padding(EdgeInsets(top: 0, leading: 72, bottom: 14, trailing: 22))
    }

    private func row(_ i: Int) -> some View {
        let version = versions[i]
        let oneOf = versions.indices.contains { $0 != i && versions[$0].repeats(version) }
        let symbol = chosen.contains(i) ? (oneOf ? "largecircle.fill.circle" : "checkmark.square.fill") : (oneOf ? "circle" : "square")
        return HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .foregroundStyle(chosen.contains(i) ? Color.accentColor : .secondary)
            Text(verbatim: version.title)
                .font(.system(size: 13))
                .lineLimit(1)
                .truncationMode(.middle)
            if version.isInstalled {
                Text("Installed")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.06)))
            }
            Spacer(minLength: 8)
            Text(Format.fonts(version.files.count))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(height: Self.rowHeight)
        .contentShape(Rectangle())
    }

    private static let rowHeight: CGFloat = 28
}

/// Damaged files by name, under the message about them.
struct DamagedFiles: View {
    let paths: [String]

    var body: some View {
        ScrollView {
            // One line each; there may be thousands.
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(paths.enumerated()), id: \.offset) { _, path in
                    Text(verbatim: path)
                        .font(.system(size: 12))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(path)
                        .frame(maxWidth: .infinity, minHeight: Self.rowHeight, alignment: .leading)
                }
            }
            .textSelection(.enabled)
        }
        .frame(height: CGFloat(min(paths.count, 8)) * Self.rowHeight)
        .padding(EdgeInsets(top: 0, leading: 72, bottom: 14, trailing: 22))
    }

    private static let rowHeight: CGFloat = 20
}

/// What 测试压缩包 found: the damaged files by name.
private struct TestedView: View {
    let result: TestResult
    let name: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if result.isGood {
                MessageView(symbol: "checkmark", tint: .secondary,
                            title: String(localized: "No damage found in \(Format.quoted(name))"), message: nil, detail: nil)
            } else {
                MessageView(symbol: "exclamationmark", tint: .orange,
                            title: String(localized: "\(Format.quoted(name)) is damaged"), message: message, detail: nil)
            }
            if !result.damaged.isEmpty { DamagedFiles(paths: result.damaged) }
        }
    }

    private var message: String {
        if result.damaged.isEmpty { return String(localized: "The damaged files can’t be identified.") }
        if result.stopped { return String(localized: "Files after this one can’t be checked.") }
        return String(localized: "\(result.damaged.count) damaged files")
    }
}

// MARK: - Footer

private struct Footer: View {
    @ObservedObject var session: ArchiveSession

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Beside three buttons there is no room for it.
            if case .browsing = session.phase, session.shownMode != .layout { InstallNote(session: session, warningsOnly: session.current?.disk != nil) }
            buttons
        }
        .controlSize(.large)
        .buttonBorderShape(.capsule)
        .padding(EdgeInsets(top: 10, leading: 12, bottom: 10, trailing: 12))
        .onChange(of: session.installable, initial: true) { _, app in
            if let app { session.readSignature(of: app) }
        }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            if session.canMount {
                Button("Mount") { session.mount() }
            }
            switch session.phase {
            case .loading:
                Spacer()
                Button("Cancel") { session.cancel() }
                    .keyboardShortcut(.cancelAction)
            case .browsing where session.offersInstall:
                if session.shownMode == .layout {
                    Spacer()
                    // Beside the button it is about, not 挂载.
                    InstallNote(session: session)
                        .multilineTextAlignment(.trailing)
                } else {
                    Spacer()
                    Button("Extract All") { session.extractAll() }
                    if !session.selection.isEmpty { Button("Extract Selected") { session.extractSelected() } }
                }
                InstallButton(session: session)
            case .browsing:
                Spacer()
                if session.selection.isEmpty {
                    Button("Extract All") { session.extractAll() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Extract All") { session.extractAll() }
                    Button("Extract Selected") { session.extractSelected() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            case .extracting(let p), .saving(let p), .testing(let p), .installing(let p), .salvaging(let p):
                if case .installing = session.phase {
                    Text("Installing…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else if case .testing = session.phase {
                    Text("Testing…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: p)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                    .padding(.trailing, 6)
                Button("Cancel") { session.cancel() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(session.isPlacingApp)
            case .password(let wrong):
                Spacer()
                Button("Cancel") { session.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button(wrong ? String(localized: "Try Again") : session.isPasswordToOpen ? String(localized: "Open") : session.isPasswordForSave ? String(localized: "Save") : session.isPasswordToInstall ? String(localized: "Install") : session.isPasswordToTest ? String(localized: "Test") : String(localized: "Extract")) {
                    NotificationCenter.default.post(name: .submitPassword, object: session)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            case .merging:
                ProgressView().controlSize(.small)
                Spacer()
                Button("Cancel") { session.cancel() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(!session.canCancelMerge)
            case .mergeClash:
                Spacer()
                Button("Skip") { session.resolveMerge(.skip) }
                Button("Replace") { session.resolveMerge(.replace) }
                Button("Keep Both") { session.resolveMerge(.keepBoth) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .conflict:
                Spacer()
                Button("Replace") { session.resolveConflict(.replace) }
                if session.canMerge {
                    Button("Merge") { session.mergeIntoExisting() }
                }
                Button("Keep Both") { session.resolveConflict(.keepBoth) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .lowSpace:
                Spacer()
                Button("Continue Extracting") { session.continueDespiteLowSpace() }
                Button("Stop") { session.cancel() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .caseCollision:
                Spacer()
                Button("Cancel") { session.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Extract and Rename") { session.extractRenamingCaseCollisions() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .license:
                Spacer()
                Button("Disagree") { session.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Agree") { session.agreeToLicense() }
                    .buttonStyle(.borderedProminent)
            case .appRunning:
                Spacer()
                Button("Cancel") { session.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Quit and Install") { session.quitAndInstall() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .installDenied:
                Spacer()
                Button("Cancel") { session.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Open System Settings") { session.openAppManagement() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .installed:
                Spacer()
                Button("Show in Finder") { session.showInstalled() }
                Button("Open") { session.openInstalled() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .choosingFonts(_, let chosen):
                Spacer()
                Button("Cancel") { session.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Install") { session.installChosenFonts() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(chosen.isEmpty)
            case .installedFonts:
                Spacer()
                Button("Open Font Book") { session.openFontBook() }
                Button { session.cancel() } label: { Text("OK").frame(minWidth: 36) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .ejectBusy:
                Spacer()
                Button("Close") { session.cancel() }
                    .keyboardShortcut(.cancelAction)
                Button("Try Again") { session.retryEject() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .problem(let p) where p.canSalvage:
                Spacer()
                Button { session.cancel() } label: { Text("OK").frame(minWidth: 36) }
                    .keyboardShortcut(.cancelAction)
                Button("Recover Files") { session.salvage() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .problem, .tested, .extractedPartly, .salvaged:
                Spacer()
                Button { session.cancel() } label: { Text("OK").frame(minWidth: 36) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}
