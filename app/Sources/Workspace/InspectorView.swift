import AppKit
import ImageIO
import QuickLookThumbnailing
import SwiftUI
import UniformTypeIdentifiers

/// Preview of the selected file: extracted into the window's temporary
/// folder once the selection settles, then thumbnailed by Quick Look.
@MainActor
final class InspectorPreview: ObservableObject {
    @Published private(set) var thumbnail: NSImage?
    /// Pixel size, for images.
    @Published private(set) var pixels: CGSize?
    private var shown: String?
    private var task: Task<Void, Never>?
    /// The extraction in flight, cancelled when the selection moves on or
    /// an extraction starts: the engine does one thing per archive at a time.
    private var sink: ProgressSink?
    /// The copy shown, removed when the selection moves on.
    private var copy: URL?
    private weak var session: ArchiveSession?

    /// Larger files are not extracted just to be previewed.
    static let sizeLimit: UInt64 = 64_000_000

    func show(_ node: Node?, in session: ArchiveSession) {
        guard node?.path != shown else { return }
        stop()
        self.session = session
        shown = node?.path
        thumbnail = nil
        pixels = nil
        // Selecting never asks for a password: an encrypted file shows its icon.
        guard let node, !node.isDir, let size = node.size, size <= Self.sizeLimit,
              !session.needsPassword(for: node) else { return }
        // The level now: a nested archive entered meanwhile has its own indices.
        let level = session.current
        task = Task { [weak self, weak session] in
            // Arrow keys pass over rows quickly: extract only where they stop.
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self, let session else { return }
            let sink = ProgressSink { _ in }
            self.sink = sink
            self.copy = session.materialize([node], from: level, sink: sink) { [weak self] result in
                guard let self, self.shown == node.path else { return }
                self.sink = nil
                switch result {
                case .success(let urls):
                    self.render(urls[0], for: node.path)
                case .failure(let e as EngineError) where e.kind == .cancelled:
                    return
                case .failure(let error):
                    // The preview is a convenience: the file's own icon stays,
                    // and opening or extracting it reports the error.
                    NSLog("Oru: no preview for %@: %@", node.path, String(describing: error))
                }
            }
        }
    }

    /// Cancels the extraction in flight and removes the copy shown.
    func stop() {
        task?.cancel()
        task = nil
        sink?.cancel()
        sink = nil
        if let copy, let session { session.windowTemps.remove(copy) }
        copy = nil
        shown = nil
    }

    private func render(_ url: URL, for path: String) {
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int {
            pixels = CGSize(width: w, height: h)
        }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        // Large enough for the gallery's stage; the inspector scales it down.
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 1024, height: 768),
                                                   scale: scale, representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { rep, error in
            DispatchQueue.main.async {
                guard self.shown == path else { return }
                if let rep {
                    self.thumbnail = rep.nsImage
                } else if let error {
                    // No thumbnail for this kind of file: its icon stays.
                    NSLog("Oru: no thumbnail for %@: %@", path, error.localizedDescription)
                }
            }
        }
    }
}

/// The workspace's right column (prototypes LayoutNone and LayoutSelected):
/// what is selected and what can be done with it, then, under 压缩包, facts
/// about the archive shown. With nothing selected the top is the archive
/// itself, by kind and size: the title already names it.
struct InspectorView: View {
    @ObservedObject var session: ArchiveSession
    @ObservedObject private var preview: InspectorPreview

    init(session: ArchiveSession) {
        self.session = session
        preview = session.preview
    }
    @State private var showingEncoding = false
    /// A long 备注 shown whole; back to its first lines in another archive.
    @State private var showingFullComment = false

    var body: some View {
        let nodes = session.selectedNodes
        VStack(alignment: .leading, spacing: 16) {
            // The gallery shows the preview large already.
            if session.viewMode != .gallery { previewBox(nodes) }
            VStack(alignment: .leading, spacing: 3) {
                Text(title(nodes))
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                let meta = meta(nodes)
                if !meta.isEmpty {
                    Text(meta)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            details(nodes)
            if !nodes.isEmpty {
                HStack(spacing: 8) {
                    if nodes.count == 1 {
                        Button { session.open(nodes[0]) } label: { Text("Open").frame(maxWidth: .infinity) }
                    }
                    Button { extractSelected(of: session) } label: { Text("Extract To…").frame(maxWidth: .infinity) }
                }
                .controlSize(.regular)
                .buttonBorderShape(.capsule)
                .disabled(!isBrowsing)
            }
            if nodes.isEmpty, session.canMount {
                Button { session.mount() } label: { Text("Mount").frame(maxWidth: .infinity) }
                    .buttonBorderShape(.capsule)
            }
            Divider()
            facts
            Spacer(minLength: 0)
        }
        .padding(EdgeInsets(top: 8, leading: 20, bottom: 20, trailing: 20))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { preview.show(nodes.count == 1 ? nodes[0] : nil, in: session) }
        .onChange(of: session.selection) { preview.show(single, in: session) }
        .onChange(of: session.levels.count) { preview.show(single, in: session) }
        .onChange(of: session.revision) {
            // An edit may have put another file where the one shown was.
            preview.stop()
            preview.show(single, in: session)
        }
        .onChange(of: session.phase) {
            // An extraction or a test waits for the preview's: give way to it.
            switch session.phase {
            case .extracting, .testing, .lowSpace: preview.stop()
            default: break
            }
        }
    }

    private var single: Node? {
        let nodes = session.selectedNodes
        return nodes.count == 1 ? nodes[0] : nil
    }

    private var isBrowsing: Bool {
        if case .browsing = session.phase { return true }
        return false
    }

    @ViewBuilder private func previewBox(_ nodes: [Node]) -> some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.primary.opacity(0.04))
            .frame(height: 162)
            .overlay {
                if nodes.count == 1, let thumb = preview.thumbnail {
                    Image(nsImage: thumb)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(8)
                } else {
                    Image(nsImage: icon(nodes))
                        .resizable()
                        .frame(width: 72, height: 72)
                }
            }
            .accessibilityHidden(true)
    }

    private func icon(_ nodes: [Node]) -> NSImage {
        switch nodes.count {
        case 0:
            // What the list shows: a folder, a nested archive, or the file opened.
            guard let l = session.current else { return Icons.forFile(session.archiveURL) }
            if !l.folder.isEmpty { return Icons.forEntry(name: l.folder, isDir: true) }
            return session.levels.count > 1 ? Icons.forEntry(name: l.title, isDir: false) : Icons.forFile(session.archiveURL)
        case 1: return session.icon(for: nodes[0])
        default: return NSImage(systemSymbolName: "square.stack", accessibilityDescription: nil)!
        }
    }

    private func title(_ nodes: [Node]) -> String {
        switch nodes.count {
        case 0:
            // The folder the list shows, or the archive at its top.
            guard let l = session.current else { return session.displayName }
            if !l.folder.isEmpty { return (l.folder as NSString).lastPathComponent }
            return Self.kind(of: l.info, disk: l.disk != nil)
        case 1: return nodes[0].name
        default: return Format.items(nodes.count)
        }
    }

    /// Under the title: what kind of item it is, or the size where the
    /// title says that already. Empty when unknown.
    private func meta(_ nodes: [Node]) -> String {
        switch nodes.count {
        case 0:
            guard let l = session.current else { return session.subtitle }
            if !l.folder.isEmpty { return String(localized: "Folder") }
            // The file itself: the one opened, or a nested archive's copy.
            // Read now, as a save rewrites it.
            let size = (try? l.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            return size.map { Format.size(UInt64($0)) } ?? ""
        case 1:
            if nodes[0].isDir { return String(localized: "Folder") }
            return UTType(filenameExtension: nodes[0].ext)?.localizedDescription ?? ""
        default:
            let files = nodes.filter { !$0.isDir }
            let sizes = files.compactMap(\.size)
            // A total is shown only when every selected file's size is known.
            guard nodes.allSatisfy({ !$0.isDir }), sizes.count == files.count else { return "" }
            return Format.size(sizes.reduce(0, +))
        }
    }

    /// How much a folder holds, or a file's size and an image's dimensions.
    @ViewBuilder private func details(_ nodes: [Node]) -> some View {
        let folder = nodes.isEmpty ? session.current?.folder ?? "" : nodes.count == 1 && nodes[0].isDir ? nodes[0].path : ""
        if !folder.isEmpty, let tree = session.current?.tree {
            VStack(spacing: 10) {
                fact("Contains") { Text(Format.items(tree.childCount(of: folder))) }
            }
            .font(.system(size: 12))
        } else if nodes.count == 1, let size = nodes[0].size {
            VStack(spacing: 10) {
                fact("Size") { Text(Format.size(size)) }
                if let px = preview.pixels {
                    fact("Dimensions") { Text(verbatim: "\(Int(px.width))×\(Int(px.height))") }
                }
            }
            .font(.system(size: 12))
        }
    }

    /// "ZIP 压缩包", from the engine's name for the format.
    static func kind(of info: ArchiveInfo, disk: Bool) -> String {
        // The engine names the file system in it.
        if disk { return String(localized: "DMG Disk Image") }
        if info.isDisc { return String(localized: "ISO Disk Image") }
        // 7-Zip names RAR 5 apart; to the user it is RAR.
        let name = info.format == "rar5" ? "RAR" : info.format.uppercased()
        return String(localized: "\(name) Archive", comment: "Kind of the archive shown, e.g. ZIP Archive")
    }

    private var isDiskImage: Bool { session.current.map { $0.disk != nil || $0.info.isDisc } ?? false }

    @ViewBuilder private var facts: some View {
        VStack(spacing: 10) {
            Group {
                if isDiskImage {
                    Text("Disk Image", comment: "Heading of the inspector's facts about the disk image shown")
                } else {
                    Text("Archive", comment: "Heading of the inspector's facts about the archive shown")
                }
            }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let total = session.totalSize {
                fact("Extracted Size") { Text(Format.size(total)) }
            }
            if let app = session.installable {
                appFacts(app)
            } else if let app = session.archivedApp {
                installedFact(DiskApp.installed(app.name))
            }
            let installedFonts = session.installableFonts.filter { FontInstall.isInstalled($0.name) }.count
            if installedFonts > 0 {
                fact("Installed") { Text(Format.fonts(installedFonts)) }
            }
            // A disk image is locked as a whole, not file by file.
            if let encryption = session.encryption, !isDiskImage {
                fact("Password") {
                    HStack(spacing: 8) {
                        switch encryption {
                        case .unencrypted: Text("None", comment: "An archive's password: it has none")
                        case .all: Text("All Files", comment: "An archive's password: every file is encrypted")
                        case .partial: Text("Some Files", comment: "An archive's password: only some files are encrypted")
                        }
                        // Only the opened archive is edited, and only a format the engine writes.
                        if session.levels.count == 1, session.current?.info.editable == true {
                            Button(encryption == .unencrypted ? "Set…" : "Change…") { session.onPasswordRequest?() }
                                .buttonStyle(.link)
                                .disabled(!session.canEdit)
                        }
                    }
                }
            }
            if let enc = session.encoding {
                fact("File Name Encoding") {
                    HStack(spacing: 8) {
                        Text(label(of: enc))
                        Button("Change…") { showingEncoding = true }
                            .buttonStyle(.link)
                            .disabled(!session.canChangeEncoding)
                            .popover(isPresented: $showingEncoding, arrowEdge: .bottom) {
                                EncodingMenu(info: enc) { id in
                                    showingEncoding = false
                                    session.setEncoding(id)
                                }
                            }
                    }
                }
            }
            // For a disk image 7-Zip gives its file system's parameters there.
            if let comment = session.current?.info.comment, !isDiskImage {
                commentFact(comment)
            }
        }
        .font(.system(size: 12))
        .onChange(of: session.levelKey) { showingFullComment = false }
        // 显示 › 更改编码… opens the menu here.
        .onReceive(NotificationCenter.default.publisher(for: .showEncodingMenu)) { n in
            if n.object as AnyObject === session, session.canChangeEncoding { showingEncoding = true }
        }
    }

    @ViewBuilder private func appFacts(_ app: DiskApp) -> some View {
        fact("App") { Text(verbatim: [app.name, app.version].compactMap { $0 }.joined(separator: " ")) }
        fact("Signature") {
            switch session.installSignature {
            case nil: ProgressView().controlSize(.mini)
            case .notarized: Text("Developer ID, notarized")
            case .developerID: Text("Developer ID")
            case .valid: Text("Valid")
            case .unsigned: Text("None", comment: "An app's code signature: it has none")
            case .invalid: Text("Not valid").foregroundStyle(.red)
            }
        }
        installedFact(app.installed)
    }

    @ViewBuilder private func installedFact(_ old: DiskApp?) -> some View {
        if let old {
            fact("Installed") {
                Text(old.version.map { String(localized: "Version \($0)") } ?? String(localized: "Yes"))
            }
        }
    }

    /// The engine detects and switches only among the encodings it lists.
    private func label(of enc: EncodingInfo) -> String {
        guard let choice = enc.choices.first(where: { $0.id == enc.current }) else {
            preconditionFailure("encoding \(enc.current) is not among the engine's choices")
        }
        return choice.localizedLabel
    }

    /// Label and value on one line, or the value under the label when the
    /// two do not fit side by side (longer languages, long encoding names).
    /// 备注: under its label, as it may run to many lines; a long one shows
    /// its first lines until 显示全部.
    private func commentFact(_ comment: String) -> some View {
        let long = comment.split(separator: "\n", omittingEmptySubsequences: false).count > Self.commentLines
            || comment.count > 160
        return VStack(alignment: .leading, spacing: 4) {
            Text("Comment", comment: "The comment stored in an archive, in the inspector").foregroundStyle(.secondary)
            Text(verbatim: comment)
                .lineLimit(showingFullComment || !long ? nil : Self.commentLines)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if long {
                Button(showingFullComment ? "Show Less" : "Show All") { showingFullComment.toggle() }
                    .buttonStyle(.link)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static let commentLines = 4

    private func fact<V: View>(_ label: LocalizedStringKey, @ViewBuilder value: () -> V) -> some View {
        let v = value()
        return ViewThatFits(in: .horizontal) {
            HStack {
                Text(label).foregroundStyle(.secondary).fixedSize()
                Spacer()
                v.fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(label).foregroundStyle(.secondary)
                v
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// 解压到…: the selection, into a folder the user picks.
}

/// 解压到…: the selection, into a folder chosen in the system's panel
/// (the inspector's button and the toolbar's).
@MainActor
func extractSelected(of session: ArchiveSession) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.prompt = String(localized: "Extract")
    panel.directoryURL = session.archiveURL.deletingLastPathComponent()
    guard panel.runModal() == .OK, let dest = panel.url else { return }
    session.extractSelected(to: dest)
}
