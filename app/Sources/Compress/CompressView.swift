import AppKit
import Combine
import SwiftUI

/// The 压缩… panel (prototype Compress.dc.html), and 存储为… of an archive,
/// which offers the same choices for what the archive holds.
@MainActor
final class CompressModel: ObservableObject {
    enum Phase: Equatable {
        case editing
        case compressing(Double)
        case conflict(String)
        case problem(ArchiveSession.Problem)
    }

    let sources: [URL]
    /// 存储为…: the archive saved, which `sources` (its file) stands for.
    let archive: ArchiveSession?
    /// Where the archive goes: at first the folder of what is compressed or saved.
    @Published var folder: URL
    let originalFolder: URL
    let totalSize: UInt64
    @Published var name: String
    @Published var usePassword = false
    @Published var password = ""
    @Published var encryption: CompressRequest.Encryption = .standard
    @Published var level: CompressRequest.Level = .normal
    enum Preset { case standard, backup }

    /// 默认: opens everywhere. 备份: a 7z that keeps what the Mac knows
    /// about the files, compressed harder.
    @Published var preset: Preset = .standard {
        didSet {
            guard preset != oldValue else { return }
            switch preset {
            case .standard:
                format = .zip
                level = .normal
            case .backup:
                format = .sevenZ
                level = .small
            }
        }
    }
    @Published var format: CompressRequest.Format = .zip {
        // A backup is 7z: choosing .zip goes back to 默认.
        didSet { if format == .zip, preset == .backup { preset = .standard } }
    }
    /// 7z only: the file names are encrypted too, so nothing is listed
    /// without the password.
    @Published var encryptNames = false
    /// 7z only: split into volumes of `volumeMB` megabytes.
    @Published var split = false
    @Published var volumeMB = 100
    @Published var trashOriginals = false
    @Published var showMore = false
    @Published private(set) var phase: Phase = .editing

    var onClose: (() -> Void)?
    private var sink: ProgressSink?
    /// A right-click 压缩 with the defaults: there is no panel to return to,
    /// so cancelling closes instead of going back to editing.
    var direct = false

    init(sources: [URL]) {
        self.sources = sources
        archive = nil
        let dir = sources[0].deletingLastPathComponent()
        folder = dir
        originalFolder = dir
        totalSize = sources.reduce(0) { $0 + Self.size(of: $1) }
        let base: String
        if sources.count == 1 {
            let s = sources[0]
            base = s.hasDirectoryPath ? s.lastPathComponent : s.deletingPathExtension().lastPathComponent
        } else {
            base = dir.lastPathComponent
        }
        name = Self.freeName(base, ext: "zip", in: dir)
        initial = settings
    }

    /// 存储为… of `archive`: its own format, when this app writes it, and
    /// how it is encrypted, chosen at first, so that saving unchanged keeps
    /// what it holds as stored.
    init(archive: ArchiveSession) {
        guard let root = archive.levels.first else { preconditionFailure("存储为… with no archive read") }
        self.archive = archive
        sources = [archive.archiveURL]
        let dir = archive.archiveURL.deletingLastPathComponent()
        folder = dir
        originalFolder = dir
        totalSize = 0
        let own = archive.ownFormat
        let chosen = own ?? .zip
        preset = own == .sevenZ ? .backup : .standard
        format = chosen
        level = own == .sevenZ ? .small : .normal
        usePassword = archive.hasPassword
        let set = archive.protection
        encryption = (set?.encryption ?? root.info.zipEncryption.map { $0 == .aes256 ? .aes256 : .standard }) ?? .standard
        encryptNames = set?.encryptNames ?? root.info.namesEncrypted
        name = Self.freeName(Placement.baseName(of: archive.archiveURL), ext: chosen.rawValue, in: dir)
        initial = settings
    }

    /// `base`, or Finder's "base 2"… if `base.ext` is taken in `folder`.
    private static func freeName(_ base: String, ext: String, in folder: URL) -> String {
        let first = folder.appendingPathComponent(base + "." + ext)
        return Placement.exists(first) ? Placement.uniqueTarget(first).deletingPathExtension().lastPathComponent : base
    }

    /// The choices that decide what is written (not its name or place).
    private struct Settings: Equatable {
        var preset: Preset
        var format: CompressRequest.Format
        var level: CompressRequest.Level
        var usePassword: Bool
        var password: String
        var encryption: CompressRequest.Encryption
        var encryptNames: Bool
        var split: Bool
    }

    private var settings: Settings {
        Settings(preset: preset, format: format, level: level, usePassword: usePassword, password: password,
                 encryption: encryption, encryptNames: encryptNames, split: split)
    }

    /// The settings as the panel opened with them.
    private var initial: Settings?

    /// 存储为… left as it opened, in the archive's own format: what the
    /// archive holds is carried over as stored, nothing compressed anew.
    var keepsData: Bool {
        guard let archive, let own = archive.ownFormat else { return false }
        return format == own && settings == initial
    }

    /// 存储为… of an archive with a password: left empty, the field keeps it.
    var keepsPassword: Bool { archive?.hasPassword == true }

    /// The places offered for the archive: the first folder, the usual
    /// ones, and one chosen with 其他….
    var locations: [URL] {
        let fm = FileManager.default
        var out = [originalFolder]
        let has = { (u: URL) in out.contains { $0.standardizedFileURL.path == u.standardizedFileURL.path } }
        for d in [FileManager.SearchPathDirectory.desktopDirectory, .documentDirectory, .downloadsDirectory] {
            if let u = fm.urls(for: d, in: .userDomainMask).first, !has(u) { out.append(u.standardizedFileURL) }
        }
        if !has(folder) { out.append(folder) }
        return out
    }

    /// 其他…: any folder, chosen in the system's panel.
    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = String(localized: "Choose")
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.folder = url.standardizedFileURL
        }
    }

    static func size(of url: URL) -> UInt64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        // The total is shown for orientation only; a file whose size cannot be
        // read here will fail loudly when the engine reads it.
        if !isDir.boolValue {
            return ((try? fm.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.uint64Value ?? 0
        }
        var total: UInt64 = 0
        let e = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])
        while let f = e?.nextObject() as? URL {
            guard let v = try? f.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  v.isRegularFile == true, let size = v.fileSize else { continue }
            total += UInt64(size)
        }
        return total
    }

    var title: String {
        if let archive { return String(localized: "Save \(Format.quoted(archive.displayName)) As") }
        return String(localized: "Compress \(Format.items(sources.count))")
    }

    var subtitle: String {
        if let archive { return archive.subtitle }
        let names = sources.prefix(3).map(\.lastPathComponent)
            .joined(separator: String(localized: ", ", comment: "Between file names in a list"))
        let more = sources.count > 3 ? String(localized: " and more", comment: "After the first three names when more are being compressed") : ""
        return Format.joined(names + more, Format.size(totalSize))
    }

    private var ext: String { format == .zip ? "zip" : "7z" }

    var output: URL { folder.appendingPathComponent(name.trimmingCharacters(in: .whitespaces) + "." + ext) }

    /// Volumes are written only for 7z (ZIP volumes are not supported).
    var splits: Bool { format == .sevenZ && split }

    var canSubmit: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty && !name.contains("/")
            && (!usePassword || !password.isEmpty || keepsPassword) && (!splits || volumeMB > 0)
    }

    /// The archive's names already in use: itself, or with volumes its first one.
    private func taken(_ url: URL) -> Bool {
        Placement.exists(url) || (splits && Placement.exists(Self.volume(url, 1)))
    }

    private static func volume(_ url: URL, _ n: Int) -> URL {
        url.appendingPathExtension(String(format: "%03d", n))
    }

    func submit() {
        guard canSubmit else { return }
        if taken(output) {
            phase = .conflict(output.lastPathComponent)
            return
        }
        run(to: output)
    }

    /// The archive saved itself, or another part of it when it is split:
    /// written over in one step once the new one is complete, never moved
    /// to the Trash first, as it is still to be read.
    private func isArchiveSaved(_ url: URL) -> Bool {
        guard let archive, let root = archive.levels.first else { return false }
        let own = archive.archiveURL.standardizedFileURL
        let url = url.standardizedFileURL
        if url == own { return true }
        let part = { (u: URL) in u.pathExtension.count == 3 && u.pathExtension.allSatisfy(\.isNumber) }
        return root.info.volumes > 1 && part(own) && part(url) && url.deletingPathExtension() == own.deletingPathExtension()
    }

    func resolveConflict(_ r: Placement.Resolution) {
        switch r {
        case .keepBoth:
            let volumes = splits
            run(to: Placement.uniqueTarget(output) { volumes && Placement.exists(Self.volume($0, 1)) })
        case .replace:
            do {
                // The archive, and every volume of an old split one.
                var old = [output]
                if splits {
                    var n = 1
                    while Placement.exists(Self.volume(output, n)) {
                        old.append(Self.volume(output, n))
                        n += 1
                    }
                }
                for url in old where Placement.exists(url) && !isArchiveSaved(url) {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                }
            } catch {
                phase = .problem(.init(title: String(localized: "Can’t compress"), message: nil, detail: error.localizedDescription))
                return
            }
            run(to: output)
        }
    }

    /// Hands 存储为… to the window, which writes it as edits are saved.
    var onSaveAs: ((ArchiveSession.SaveAsPlan) -> Void)?

    private func run(to out: URL) {
        if let archive {
            let password: ArchiveSession.SaveAsPlan.Password = !usePassword ? .none : password.isEmpty ? .current : .new(password)
            onSaveAs?(ArchiveSession.SaveAsPlan(
                target: isArchiveSaved(out) ? archive.archiveURL : out, format: format, level: level, password: password,
                encryption: encryption, encryptNames: encryptNames,
                volumeSize: splits ? UInt64(volumeMB) * 1_000_000 : nil,
                keepMacMetadata: preset == .backup && format == .sevenZ, keepsData: keepsData))
            return
        }
        let staging: URL
        do {
            staging = try Placement.makeCompressStaging(for: out)
        } catch {
            phase = .problem(.init(title: String(localized: "Can’t compress"), message: nil, detail: error.localizedDescription))
            return
        }
        let req = CompressRequest(
            sources: sources.map(\.path), output: staging.appendingPathComponent(out.lastPathComponent).path,
            format: format,
            password: usePassword ? password : nil,
            // ZIP chooses how to encrypt; 7z always uses AES-256.
            encryption: usePassword && format == .zip ? encryption : nil,
            encryptNames: usePassword && format == .sevenZ && encryptNames,
            volumeSize: splits ? UInt64(volumeMB) * 1_000_000 : nil,
            level: level,
            keepMacMetadata: preset == .backup && format == .sevenZ,
            windowsNames: preset != .backup,
            comment: nil)
        let sink = ProgressSink { [weak self] p in
            Task { @MainActor in
                guard let self, case .compressing = self.phase else { return }
                self.phase = .compressing(p)
            }
        }
        self.sink = sink
        phase = .compressing(0)
        let trash = trashOriginals
        let sources = self.sources
        let folder = self.folder
        Task.detached(priority: .userInitiated) {
            let r = Result { () throws -> [URL] in
                // Whatever happens, the staging folder goes; on success what
                // was written (the archive, or each of its volumes) is moved
                // out first.
                defer { Self.removeStaging(staging) }
                let result = try Engine.compress(req, sink: sink)
                return try result.outputs.map { path in
                    let written = URL(fileURLWithPath: path)
                    let placed = folder.appendingPathComponent(written.lastPathComponent)
                    try FileManager.default.moveItem(at: written, to: placed)
                    return placed
                }
            }
            await MainActor.run { self.done(r, trash: trash, sources: sources) }
        }
    }

    nonisolated private static func removeStaging(_ staging: URL) {
        do {
            try FileManager.default.removeItem(at: staging)
        } catch {
            NSLog("Oru: could not remove compress staging folder %@: %@", staging.path, error.localizedDescription)
        }
    }

    private func done(_ r: Result<[URL], Error>, trash: Bool, sources: [URL]) {
        sink = nil
        switch r {
        case .success(let placed):
            if trash {
                do {
                    for s in sources { try FileManager.default.trashItem(at: s, resultingItemURL: nil) }
                } catch {
                    phase = .problem(.init(title: String(localized: "Can’t move the originals to the Trash"), message: nil, detail: error.localizedDescription))
                    return
                }
            }
            NSWorkspace.shared.activateFileViewerSelecting(placed)
            onClose?()
        case .failure(let e as EngineError) where e.kind == .cancelled:
            if direct { onClose?() } else { phase = .editing }
        case .failure(let e):
            phase = .problem(Self.problem(for: e))
        }
    }

    static func problem(for error: Error) -> ArchiveSession.Problem {
        guard let e = error as? EngineError else {
            return .init(title: String(localized: "Can’t compress"), message: nil, detail: String(describing: error))
        }
        let detail = [e.kind.rawValue, e.detail].compactMap { $0 }.joined(separator: ": ")
        switch e.kind {
        case .nameCollision:
            return .init(title: String(localized: "Can’t compress"), message: String(localized: "Two files would have the same name after being renamed to work on Windows."), detail: detail)
        case .diskFull:
            return .init(title: String(localized: "Can’t compress"), message: String(localized: "There isn’t enough disk space."), detail: detail)
        case .serviceLost:
            // The engine service ended mid-call; a fresh one starts on retry.
            return .init(title: String(localized: "Can’t compress"), message: String(localized: "Something went wrong while compressing. You can try again."), detail: detail)
        default:
            return .init(title: String(localized: "Can’t compress"), message: nil, detail: detail)
        }
    }

    func cancel() {
        switch phase {
        case .compressing: sink?.cancel()
        case .conflict, .problem:
            if direct { onClose?() } else { phase = .editing }
        case .editing: onClose?()
        }
    }
}

struct CompressView: View {
    @ObservedObject var model: CompressModel
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch model.phase {
                case .conflict(let n):
                    message(symbol: "doc.on.doc", tint: .secondary, title: String(localized: "\(Format.quoted(n)) already exists"), text: nil)
                case .problem(let p):
                    message(symbol: "exclamationmark", tint: .orange, title: p.title, text: p.message)
                default:
                    form
                }
            }
            Divider().opacity(0.6)
            footer
        }
        .frame(width: 520)
        .background(.background)
        .onAppear { nameFocused = true }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                StackedIcons(urls: Array(model.sources.prefix(3)))
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.title).font(.system(size: 15, weight: .semibold))
                    Text(model.subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            HStack(spacing: 0) {
                TextField("Name", text: $model.name)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .focused($nameFocused)
                    .onSubmit { model.submit() }
                    .padding(.horizontal, 12)
                Divider().frame(height: 20)
                Picker("Format", selection: $model.format) {
                    Text(".zip").tag(CompressRequest.Format.zip)
                    Text(".7z").tag(CompressRequest.Format.sevenZ)
                }
                .pickerStyle(.menu)
                .buttonStyle(.borderless)
                .labelsHidden()
                .fixedSize()
                .padding(.horizontal, 8)
            }
            .frame(height: 36)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.045)))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(nameFocused ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.08), lineWidth: nameFocused ? 1.5 : 0.5))
            .disabled(isBusy)

            location
                .disabled(isBusy)

            HStack(spacing: 10) {
                presetCard(.standard, symbol: "paperplane", title: "Default", subtitle: "Opens anywhere")
                presetCard(.backup, symbol: "archivebox", title: "Backup", subtitle: "Keeps Mac info, smaller")
            }
            .disabled(isBusy)

            Group {
                VStack(spacing: 0) {
                    row {
                        Text("Password")
                        Spacer()
                        Toggle("Password", isOn: $model.usePassword.animation(.easeOut(duration: 0.15)))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .labelsHidden()
                    }
                    if model.usePassword {
                        Divider().padding(.leading, 12)
                        row {
                            SecureField(model.keepsPassword ? String(localized: "Keep the current password") : String(localized: "Password"),
                                        text: $model.password)
                                .textFieldStyle(.roundedBorder)
                                .labelsHidden()
                        }
                        Divider().padding(.leading, 12)
                        if model.format == .zip {
                            row {
                                Text("Encryption")
                                Spacer()
                                Picker("Encryption", selection: $model.encryption) {
                                    Text("Standard (opens with Windows’ built-in tool)").tag(CompressRequest.Encryption.standard)
                                    Text("AES-256 (more secure)").tag(CompressRequest.Encryption.aes256)
                                }
                                .labelsHidden()
                                .fixedSize()
                            }
                        } else {
                            row {
                                Toggle("Encrypt file names", isOn: $model.encryptNames)
                                    .toggleStyle(.checkbox)
                                Spacer()
                            }
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.04)))

                DisclosureGroup(isExpanded: $model.showMore.animation(.easeOut(duration: 0.15))) {
                    VStack(spacing: 0) {
                        row {
                            Text("Compression")
                            Spacer()
                            Picker("Compression", selection: $model.level) {
                                Text("Faster").tag(CompressRequest.Level.fast)
                                Text("Standard").tag(CompressRequest.Level.normal)
                                Text("Smaller").tag(CompressRequest.Level.small)
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .fixedSize()
                        }
                        if model.format == .sevenZ {
                            Divider().padding(.leading, 12)
                            row {
                                Toggle("Split into parts of up to", isOn: $model.split)
                                    .toggleStyle(.checkbox)
                                Spacer()
                                TextField("Part size", value: $model.volumeMB, format: .number)
                                    .textFieldStyle(.roundedBorder)
                                    .multilineTextAlignment(.trailing)
                                    .labelsHidden()
                                    .frame(width: 64)
                                    .disabled(!model.split)
                                Text("MB")
                            }
                        }
                        // 存储为… leaves the archive where it is.
                        if model.archive == nil {
                            Divider().padding(.leading, 12)
                            row {
                                Toggle("Move originals to the Trash afterwards", isOn: $model.trashOriginals)
                                    .toggleStyle(.checkbox)
                                Spacer()
                            }
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.04)))
                    .padding(.top, 8)
                } label: {
                    Text("More Options").font(.system(size: 13))
                }
                .disclosureGroupStyle(WholeRowDisclosureStyle())
            }
            .disabled(isBusy)
        }
        .font(.system(size: 13))
        .padding(EdgeInsets(top: 22, leading: 22, bottom: 18, trailing: 22))
    }

    /// 位置: the folder the archive goes in, with the usual ones and 其他….
    private var location: some View {
        HStack(spacing: 10) {
            Text("Location")
            Menu {
                ForEach(model.locations, id: \.self) { url in
                    Button {
                        model.folder = url
                    } label: {
                        Label { Text(verbatim: Self.name(of: url)) } icon: { Image(nsImage: Self.icon(of: url)) }
                    }
                }
                Divider()
                Button("Other…") { model.chooseFolder() }
            } label: {
                HStack(spacing: 6) {
                    Image(nsImage: Self.icon(of: model.folder))
                        .resizable()
                        .frame(width: 16, height: 16)
                    Text(verbatim: Self.name(of: model.folder))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .frame(height: 30)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.045)))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
        }
    }

    /// A folder as Finder names it (下载, not Downloads).
    private static func name(of url: URL) -> String {
        FileManager.default.displayName(atPath: url.path)
    }

    private static func icon(of url: URL) -> NSImage {
        let image = NSWorkspace.shared.icon(forFile: url.path)
        image.size = NSSize(width: 16, height: 16)
        return image
    }

    private func presetCard(_ preset: CompressModel.Preset, symbol: String, title: LocalizedStringKey, subtitle: LocalizedStringKey) -> some View {
        let on = model.preset == preset
        return Button {
            model.preset = preset
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(on ? Color.accentColor : .secondary)
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(subtitle).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(on ? Color.accentColor.opacity(0.07) : Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(on ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: on ? 1.5 : 0.5))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func row<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        HStack(spacing: 10) { c() }
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            .padding(.horizontal, 12)
    }

    private func message(symbol: String, tint: Color, title: String, text: String?) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Circle().fill(tint.opacity(0.14)).frame(width: 36, height: 36)
                .overlay(Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(tint))
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.system(size: 15, weight: .semibold))
                if let text { Text(text).font(.system(size: 13)).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
        }
        .padding(EdgeInsets(top: 20, leading: 22, bottom: 20, trailing: 22))
    }

    private var isBusy: Bool {
        if case .compressing = model.phase { return true }
        return false
    }

    private var footer: some View {
        HStack(spacing: 8) {
            switch model.phase {
            case .editing:
                Spacer()
                Button("Cancel") { model.cancel() }.keyboardShortcut(.cancelAction)
                Button(model.archive == nil ? String(localized: "Compress") : String(localized: "Save")) { model.submit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canSubmit)
            case .compressing(let p):
                ProgressView(value: p).progressViewStyle(.linear).controlSize(.small)
                    .frame(maxWidth: .infinity).padding(.trailing, 6)
                Button("Cancel") { model.cancel() }.keyboardShortcut(.cancelAction)
            case .conflict:
                Spacer()
                Button("Cancel") { model.cancel() }.keyboardShortcut(.cancelAction)
                Button("Replace") { model.resolveConflict(.replace) }
                Button("Keep Both") { model.resolveConflict(.keepBoth) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .problem:
                Spacer()
                Button("OK") { model.cancel() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .controlSize(.large)
        .buttonBorderShape(.capsule)
        .padding(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
    }
}

/// The system's style opens only from its small triangle; this one opens
/// from anywhere in the row.
private struct WholeRowDisclosureStyle: DisclosureGroupStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                configuration.$isExpanded.wrappedValue.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                    configuration.label
                }
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? Text("Expanded", comment: "Read by VoiceOver: whether More Options is open") : Text("Collapsed", comment: "Read by VoiceOver: whether More Options is open"))
            if configuration.isExpanded { configuration.content }
        }
    }
}

/// Up to three Finder icons fanned out, as in the prototype's header.
private struct StackedIcons: View {
    let urls: [URL]

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            ForEach(Array(urls.enumerated().reversed()), id: \.offset) { i, url in
                Image(nsImage: Icons.forFile(url))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 40, height: 40)
                    .rotationEffect(.degrees(urls.count == 1 ? 0 : [-8.0, 4.0, 0][i]))
                    .offset(x: CGFloat(i) * 9, y: CGFloat(-i) * 3)
                    .shadow(color: .black.opacity(0.12), radius: 1.5, y: 1)
            }
        }
        .frame(width: 58, height: 48, alignment: .bottomLeading)
    }
}

@MainActor
final class CompressWindowController: NSWindowController, NSWindowDelegate {
    let model: CompressModel
    var onClosed: ((CompressWindowController) -> Void)?

    init(sources: [URL]) {
        model = CompressModel(sources: sources)
        let panel = MiniPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 300),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.title = String(localized: "Compress")
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(b)?.isHidden = true
        }
        let host = NSHostingController(rootView: CompressView(model: model))
        host.sizingOptions = [.preferredContentSize]
        // The title bar is transparent and empty: no inset, content starts at the top.
        host.safeAreaRegions = []
        panel.contentViewController = host
        super.init(window: panel)
        panel.delegate = self
        panel.onCancel = { [weak model] in model?.cancel() }
        model.onClose = { [weak self] in self?.close() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    func showCentered() {
        window?.layoutIfNeeded()
        window?.center()
        window?.makeKeyAndOrderFront(nil)
    }

    /// Set while a right-click 压缩 runs with the panel not yet shown.
    private var pendingReveal: AnyCancellable?

    /// For a right-click 压缩: compresses with the defaults and no panel. It
    /// appears on a conflict or problem, or after a second to show progress.
    func compressWhenNeeded() {
        model.direct = true
        pendingReveal = model.$phase.sink { [weak self] phase in
            if case .compressing = phase { return }
            DispatchQueue.main.async { self?.reveal() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.reveal() }
        model.submit()
    }

    private func reveal() {
        guard pendingReveal != nil else { return }
        pendingReveal = nil
        showCentered()
        // Finder stays active after a right-click and does not hand over
        // activation, so the cooperative activate() is refused; the user
        // must be able to type a password or press Return here.
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        pendingReveal = nil
        onClosed?(self)
    }
}
