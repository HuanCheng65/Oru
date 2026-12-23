import SwiftUI

struct CompressView: View {
    @ObservedObject var model: CompressModel
    @ObservedObject private var presets = PresetStore.shared
    @FocusState private var nameFocused: Bool
    @State private var savingPreset = false

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch model.phase {
                case .conflict(let n):
                    message(symbol: "doc.on.doc", tint: .secondary, title: String(localized: "\(Format.quoted(n)) already exists"), text: nil)
                case .onlyInArchive(let paths):
                    VStack(alignment: .leading, spacing: 0) {
                        message(symbol: "doc.zipper", tint: .secondary, title: String(localized: "\(paths.count) files are only in the archive"),
                                text: String(localized: "They’re no longer among what you’re compressing."))
                        DamagedFiles(paths: paths)
                    }
                case .made(let placed, let password):
                    made(placed, password)
                case .problem(let p):
                    message(symbol: "exclamationmark", tint: .orange, title: p.title, text: p.message)
                default:
                    switch model.page {
                    case .main: form
                    case .exclude: ExcludePage(model: model)
                    case .sensitive: SensitivePage(model: model)
                    }
                }
            }
            Divider().opacity(0.6)
            footer
        }
        .frame(width: 520)
        .background(.background)
        .onAppear { nameFocused = true }
        .task(id: model.oldPlace) { await model.lookForOld() }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            Group {
                nameField
                HStack(spacing: 10) {
                    Text("Location")
                    LocationMenu(model: model)
                }
                presetSection
                mainOptions
                DisclosureGroup(isExpanded: $model.showMore.animation(.easeOut(duration: 0.15))) {
                    moreOptions.padding(.top, 8)
                } label: {
                    Text("More Options").font(.system(size: 13))
                }
                .disclosureGroupStyle(WholeRowDisclosureStyle())
                notice
                if model.canUpdate, let old = model.old {
                    Notice(symbol: "doc.zipper", tint: .secondary, title: String(localized: "\(Format.quoted(old.url.lastPathComponent)) already exists"), text: nil) {
                        Button("Update") { model.update() }
                    }
                }
            }
            .disabled(isBusy)
        }
        .font(.system(size: 13))
        .padding(EdgeInsets(top: 22, leading: 22, bottom: 18, trailing: 22))
    }

    private var header: some View {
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
            Spacer(minLength: 0)
            Text(model.sizeText)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize()
        }
    }

    private var nameField: some View {
        HStack(spacing: 0) {
            Group {
                if model.separately {
                    Text("Each item’s own name")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    TextField("Name", text: $model.name)
                        .textFieldStyle(.plain)
                        .focused($nameFocused)
                        .onSubmit { model.submit() }
                }
            }
            .font(.system(size: 14))
            .padding(.horizontal, 12)
            Divider().frame(height: 20)
            Picker("Format", selection: $model.options.format) {
                ForEach(CompressRequest.Format.all, id: \.self) { Text(verbatim: "." + $0.rawValue).tag($0) }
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
    }

    // MARK: Presets

    /// Two rows of three; with more presets than fit, the last place is a
    /// menu of the others.
    private static let places = 6

    private var presetSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Text("Presets").foregroundStyle(.secondary)
                Spacer()
                if model.isModified {
                    Button("Restore") { model.restore() }
                    if let p = model.preset, !p.isBuiltIn {
                        Button("Update") { model.updatePreset() }
                    }
                    Button("Save as Preset…") { savingPreset = true }
                        .popover(isPresented: $savingPreset, arrowEdge: .bottom) {
                            PresetEditor(title: String(localized: "New Preset"), name: "", symbol: model.preset?.symbol ?? "star") { name, symbol in
                                model.saveAsPreset(name: name, symbol: symbol)
                            }
                        }
                }
            }
            .buttonStyle(.link)
            .frame(height: 18)

            let all = presets.presets
            let shown = all.count > Self.places ? Array(all.prefix(Self.places - 1)) : all
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach(shown) { p in
                    Button { model.choose(p) } label: {
                        PresetCard(symbol: p.symbol, name: p.name, summary: p.summary,
                                   isOn: model.presetID == p.id, isModified: model.isModified)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(model.presetID == p.id ? .isSelected : [])
                }
                if all.count > shown.count { others(Array(all.dropFirst(shown.count))) }
            }
        }
    }

    private func others(_ others: [CompressPreset]) -> some View {
        let chosen = others.first { $0.id == model.presetID }
        return Menu {
            ForEach(others) { p in
                Button { model.choose(p) } label: { Label(p.name, systemImage: p.symbol) }
            }
        } label: {
            PresetCard(symbol: chosen?.symbol ?? "ellipsis", name: chosen?.name ?? String(localized: "More", comment: "The menu of the presets that have no room of their own"),
                       summary: chosen?.summary ?? String(localized: "\(others.count) presets"),
                       isOn: chosen != nil, isModified: model.isModified)
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(10)
                }
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }

    // MARK: Options

    private var mainOptions: some View {
        OptionGroup {
            OptionRow {
                Text("Password")
                Spacer()
                if model.options.format.isTar {
                    Text("TAR doesn’t support passwords")
                } else {
                    toggle("Password", $model.options.usePassword.animation(.easeOut(duration: 0.15)))
                }
            }
            .foregroundStyle(model.options.format.isTar ? .tertiary : .primary)
            if model.needsPassword {
                RowDivider()
                OptionRow {
                    Group {
                        if model.passwordIsGenerated {
                            TextField("Password", text: $model.password).font(.system(size: 13, design: .monospaced))
                        } else {
                            SecureField(model.keepsPassword ? String(localized: "Keep the current password") : String(localized: "Password"),
                                        text: $model.password)
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    // 存储为… leaves its panel before the archive is written, with nowhere to pass the password on.
                    PasswordBookMenu(generate: model.archive == nil ? { model.generatePassword() } : nil) { model.password = $0 }
                }
                RowDivider()
                if model.options.format == .zip {
                    OptionRow {
                        Text("Encryption")
                        Spacer()
                        Picker("Encryption", selection: $model.options.encryption) {
                            Text("Standard (opens with Windows’ built-in tool)").tag(CompressRequest.Encryption.standard)
                            Text("AES-256 (more secure)").tag(CompressRequest.Encryption.aes256)
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                } else {
                    switchRow("Encrypt file names", $model.options.encryptNames)
                }
            }
            // 存储为… keeps all the archive holds.
            if model.archive == nil {
                RowDivider()
                Button { model.page = .exclude } label: {
                    OptionRow {
                        Text("Exclude Files")
                        Spacer()
                        Text(excludedText).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if model.sources.count > 1 {
                    RowDivider()
                    switchRow("Compress each item separately", $model.separately)
                }
            }
        }
    }

    private var excludedText: String {
        guard let scanned = model.scanned else { return "" }
        return scanned.excluded.isEmpty ? String(localized: "None") : Format.items(scanned.excluded.count)
    }

    private var moreOptions: some View {
        OptionGroup {
            OptionRow {
                Text("Compression")
                Spacer()
                Picker("Compression", selection: Binding(get: { model.options.effectiveLevel }, set: { model.options.level = $0 })) {
                    Text("Pack only").tag(CompressRequest.Level.store)
                        .selectionDisabled([.tarXz, .tarZst].contains(model.options.format))
                    Text("Faster").tag(CompressRequest.Level.fast)
                    Text("Standard").tag(CompressRequest.Level.normal)
                    Text("Smaller").tag(CompressRequest.Level.small)
                }
                .labelsHidden()
                .fixedSize()
                .disabled(model.options.format == .tar)
            }
            RowDivider()
            OptionRow {
                Text("Split into parts")
                Spacer()
                if model.options.split {
                    TextField("Part size", value: $model.options.volumeSize, format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .labelsHidden()
                        .frame(width: 64)
                    Picker("Unit", selection: $model.options.volumeUnit) {
                        Text(verbatim: "MB").tag(CompressOptions.VolumeUnit.mb)
                        Text(verbatim: "GB").tag(CompressOptions.VolumeUnit.gb)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                toggle("Split into parts", $model.options.split)
            }
            RowDivider()
            switchRow("Keep Mac info", $model.options.keepMacMetadata)
            RowDivider()
            switchRow("Change file names Windows doesn’t support", $model.options.windowsNames)
            // 存储为… leaves the archive where it is.
            if model.archive == nil {
                RowDivider()
                switchRow("Test the archive afterwards", $model.testAfter)
                RowDivider()
                switchRow("Move originals to the Trash", $model.trashOriginals)
                    .disabled(model.copies)
            }
        }
    }

    private func toggle(_ title: LocalizedStringKey, _ on: Binding<Bool>) -> some View {
        Toggle(title, isOn: on).toggleStyle(.switch).controlSize(.small).labelsHidden()
    }

    private func switchRow(_ title: LocalizedStringKey, _ on: Binding<Bool>) -> some View {
        OptionRow {
            Text(title)
            Spacer()
            toggle(title, on)
        }
    }

    // MARK: Notices

    /// What to know before compressing.
    @ViewBuilder private var notice: some View {
        if let failure = model.scanFailure {
            Notice(title: String(localized: "Can’t read the files to compress"), text: failure) {}
        } else if model.leavesNothing {
            Notice(title: String(localized: "All files are excluded"), text: nil) {
                Button("Show") { model.page = .exclude }
            }
        } else if !model.reminders.isEmpty {
            Notice(title: String(localized: "May contain sensitive files"), text: sensitiveNames) {
                Button("Show") { model.showSensitive() }
                Button("Exclude") { model.options.sensitiveFiles = .exclude }
            }
        }
    }

    private var sensitiveNames: String {
        let files = model.reminders
        let names = files.prefix(3).map { ($0.path as NSString).lastPathComponent }
            .joined(separator: String(localized: ", ", comment: "Between file names in a list"))
        return names + (files.count > 3 ? String(localized: " and more", comment: "After the first three names when more are being compressed") : "")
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

    /// The password to pass on with the archive.
    private func made(_ placed: [URL], _ password: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            message(symbol: "key", tint: .secondary,
                    title: placed.count == 1 ? String(localized: "Password for \(Format.quoted(placed[0].lastPathComponent))")
                        : String(localized: "Password for \(placed.count) archives"),
                    text: model.copies ? String(localized: "The archive has been copied. Paste it before you copy the password.") : nil)
            Text(verbatim: password)
                .font(.system(size: 15, design: .monospaced))
                .textSelection(.enabled)
                .padding(EdgeInsets(top: 0, leading: 72, bottom: 20, trailing: 22))
        }
    }

    private var isBusy: Bool {
        if case .compressing = model.phase { return true }
        return false
    }

    private var footer: some View {
        HStack(spacing: 8) {
            switch model.phase {
            case .editing where model.page != .main:
                Spacer()
                Button(String(localized: "Close page", defaultValue: "Done", comment: "Button: back from a page of the compress window")) { model.page = .main }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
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
                if model.canUpdate {
                    Button("Update") { model.update() }
                }
                Button("Keep Both") { model.resolveConflict(.keepBoth) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .made(_, let password):
                Spacer()
                Button("Copy Password") { Clipboard.copyPassword(password) }
                Button(String(localized: "Close page", defaultValue: "Done", comment: "Button: back from a page of the compress window")) { model.cancel() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            case .onlyInArchive:
                Spacer()
                Button("Cancel") { model.cancel() }.keyboardShortcut(.cancelAction)
                Button("Remove") { model.resolveOnlyInArchive(remove: true) }
                Button("Keep") { model.resolveOnlyInArchive(remove: false) }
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

/// Rows of options on one rounded ground.
struct OptionGroup<C: View>: View {
    @ViewBuilder let content: C

    var body: some View {
        VStack(spacing: 0) { content }
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.04)))
    }
}

struct OptionRow<C: View>: View {
    @ViewBuilder let content: C

    var body: some View {
        HStack(spacing: 10) { content }
            .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            .padding(.horizontal, 12)
    }
}

struct RowDivider: View {
    var body: some View { Divider().padding(.leading, 12) }
}

private struct Notice<Actions: View>: View {
    var symbol = "exclamationmark.circle.fill"
    var tint = Color.orange
    let title: String
    let text: String?
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 18))
                .foregroundStyle(tint == .orange ? .white : tint, tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                if let text {
                    Text(text).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                }
            }
            Spacer(minLength: 0)
            actions.buttonBorderShape(.capsule)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(tint.opacity(0.1)))
    }
}

private struct PresetCard: View {
    let symbol: String
    let name: String
    let summary: String
    let isOn: Bool
    let isModified: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isOn ? Color.accentColor : .secondary)
                    .frame(width: 18)
                Text(name).font(.system(size: 13, weight: .semibold))
            }
            Text(summary).font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .truncationMode(.tail)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 11)
        .frame(height: 56)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(isOn ? Color.accentColor.opacity(0.07) : Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(isOn ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: isOn ? 1.5 : 0.5))
        .overlay(alignment: .topTrailing) {
            if isOn && isModified {
                Circle().fill(.orange).frame(width: 7, height: 7).padding(9)
                    .accessibilityLabel(Text("Modified", comment: "Read by VoiceOver: the options differ from the preset's"))
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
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
        .frame(width: 40 + CGFloat(urls.count - 1) * 9, height: 48, alignment: .bottomLeading)
    }
}
