import AppKit
import SwiftUI

/// The title of a page of the compress window, with the way back.
private struct PageHeader: View {
    let title: LocalizedStringKey
    var detail = ""
    let back: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: back) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 22, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .accessibilityLabel(Text("Back"))
            Text(title).font(.system(size: 15, weight: .semibold))
            Spacer()
            Text(detail).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

/// Files with a tick for those that are compressed; scrolls when long.
private struct FileList<Item: Identifiable, Row: View>: View {
    let items: [Item]
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(items) { item in
                    if item.id != items.first?.id { RowDivider() }
                    HStack(spacing: 10) { row(item) }
                        .padding(.horizontal, 12)
                        .frame(height: 34)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(CGFloat(items.count) * 35 - 1, 260))
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.04)))
    }
}

private struct Tick: View {
    let path: String
    let isOn: Binding<Bool>

    var body: some View {
        Toggle(isOn: isOn) {
            Text(verbatim: path).lineLimit(1).truncationMode(.middle)
        }
        .toggleStyle(.checkbox)
        .help(path)
    }
}

/// 排除文件: the rules, and what they leave out.
struct ExcludePage: View {
    @ObservedObject var model: CompressModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(title: "Exclude Files", detail: sizes) { model.page = .main }
            OptionGroup {
                if model.scanned?.hasGitIgnored == true || model.options.excludeGitIgnored {
                    rule("Files ignored by Git", .git, $model.options.excludeGitIgnored)
                    RowDivider()
                }
                if model.scanned?.hasVersionControl == true || model.options.excludeVersionControl {
                    rule("Version control folders", .versionControl, $model.options.excludeVersionControl)
                    RowDivider()
                }
                OptionRow {
                    Text("Sensitive files")
                    Spacer()
                    Picker("Sensitive files", selection: $model.options.sensitiveFiles) {
                        Text("Remind").tag(CompressOptions.SensitiveFiles.remind)
                        Text("Exclude").tag(CompressOptions.SensitiveFiles.exclude)
                        Text("Include").tag(CompressOptions.SensitiveFiles.include)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Names").foregroundStyle(.secondary)
                NameTokens(names: $model.options.excludedNames)
                if !model.suggestedNames.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(model.suggestedNames, id: \.self) { name in
                            Button { model.options.excludedNames.append(name) } label: {
                                Label { Text(verbatim: name) } icon: { Image(systemName: "plus") }
                            }
                        }
                    }
                    .controlSize(.small)
                    .buttonBorderShape(.capsule)
                }
            }
            if let failure = model.scanFailure {
                Label(failure, systemImage: "exclamationmark.circle.fill").foregroundStyle(.orange)
            }
            if !model.leftOut.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Files not compressed").foregroundStyle(.secondary)
                    FileList(items: model.leftOut) { item in
                        Tick(path: model.shownPath(item.path),
                             isOn: Binding(get: { model.putBack[item.path] != nil }, set: { model.setPutBack(item, $0) }))
                        Spacer(minLength: 8)
                        Text(Format.size(item.size)).foregroundStyle(.secondary).monospacedDigit().fixedSize()
                    }
                }
            }
        }
        .font(.system(size: 13))
        .padding(EdgeInsets(top: 18, leading: 22, bottom: 18, trailing: 22))
    }

    /// Before and after, once something is left out.
    private var sizes: String {
        guard let s = model.scanned else { return "" }
        return s.size == s.totalSize ? Format.size(s.size) : "\(Format.size(s.totalSize)) → \(Format.size(s.size))"
    }

    private func rule(_ title: LocalizedStringKey, _ rule: ExcludedItem.Rule, _ on: Binding<Bool>) -> some View {
        OptionRow {
            Text(title)
            Spacer()
            if on.wrappedValue {
                Text(Format.size(model.size(leftOutBy: rule))).foregroundStyle(.secondary).monospacedDigit()
            }
            Toggle(title, isOn: on).toggleStyle(.switch).controlSize(.small).labelsHidden()
        }
    }
}

/// The sensitive files found, to choose which are compressed.
struct SensitivePage: View {
    @ObservedObject var model: CompressModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageHeader(title: "May contain sensitive files") { model.page = .main }
            FileList(items: model.sensitiveShown) { file in
                Tick(path: model.shownPath(file.path),
                     isOn: Binding(get: { model.isCompressed(file) }, set: { model.setCompressed(file, $0) }))
                Spacer(minLength: 8)
                Text(file.kind.title).foregroundStyle(.secondary).fixedSize()
            }
            Text("Only the selected files are compressed.").foregroundStyle(.secondary)
        }
        .font(.system(size: 13))
        .padding(EdgeInsets(top: 18, leading: 22, bottom: 18, trailing: 22))
    }
}

private extension SensitiveFile.Kind {
    var title: LocalizedStringKey {
        switch self {
        case .environment: "Environment variables"
        case .sshKey: "SSH private key"
        case .certificate: "Certificate or private key"
        case .passwords: "Passwords"
        case .credentials: "Sign-in credentials"
        case .terraform: "Terraform state"
        }
    }
}

/// Names to leave out, in the system's token field.
private struct NameTokens: NSViewRepresentable {
    @Binding var names: [String]

    func makeCoordinator() -> Coordinator { Coordinator($names) }

    func makeNSView(context: Context) -> NSTokenField {
        let f = NSTokenField()
        f.delegate = context.coordinator
        f.tokenizingCharacterSet = CharacterSet(charactersIn: ",，")
        f.placeholderString = "*.log"
        f.controlSize = .large
        f.setAccessibilityLabel(String(localized: "Names"))
        f.objectValue = names
        return f
    }

    func updateNSView(_ f: NSTokenField, context: Context) {
        context.coordinator.names = $names
        // Not while a name is typed, which would drop it.
        if context.coordinator.sent != names {
            f.objectValue = names
            context.coordinator.sent = names
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView f: NSTokenField, context: Context) -> CGSize? {
        guard let width = proposal.width, let cell = f.cell else { return nil }
        let size = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10_000))
        return CGSize(width: width, height: size.height)
    }

    @MainActor final class Coordinator: NSObject, NSTokenFieldDelegate {
        var names: Binding<[String]>
        /// The names last exchanged with the field.
        var sent: [String]

        init(_ names: Binding<[String]>) {
            self.names = names
            sent = names.wrappedValue
        }

        private func send(_ f: NSTokenField) {
            guard let tokens = f.objectValue as? [String] else { preconditionFailure("the token field holds other than strings") }
            var seen = Set<String>()
            let new = tokens.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && seen.insert($0).inserted }
            guard new != sent else { return }
            sent = new
            names.wrappedValue = new
        }

        /// Once each name is a token: one was finished, or taken out.
        func controlTextDidChange(_ n: Notification) {
            guard let f = n.object as? NSTokenField, let text = f.currentEditor()?.string,
                  text.allSatisfy({ $0 == "\u{FFFC}" }) else { return }
            send(f)
        }

        func tokenField(_ f: NSTokenField, shouldAdd tokens: [Any], at index: Int) -> [Any] {
            // The field holds them only after this returns.
            DispatchQueue.main.async { self.send(f) }
            return tokens
        }

        func controlTextDidEndEditing(_ n: Notification) {
            guard let f = n.object as? NSTokenField else { return }
            send(f)
        }
    }
}
