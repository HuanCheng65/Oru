import LocalAuthentication
import SwiftUI

/// 设置 › 密码 (prototype PwBook.dc.html): 密码本, and the passwords
/// remembered for one archive each.
struct PasswordSettings: View {
    @ObservedObject private var book = PasswordBook.shared
    @State private var selected: PasswordBook.Entry.ID?
    /// Rows whose password is shown, once the user has proven who they are.
    @State private var shown: Set<PasswordBook.Entry.ID> = []
    @State private var unlocked = false
    @State private var editing: Editing?
    @State private var deleting: PasswordBook.Entry?
    @State private var remembered: Result<Int, Error>?
    @State private var confirmingForget = false
    @State private var failure: String?

    private struct Editing: Identifiable {
        let id = UUID()
        /// nil for a new one.
        let entry: PasswordBook.Entry?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Password Book").font(.headline)
                list
                Text("Oru tries these passwords when you open an encrypted archive. They’re kept in this Mac’s keychain.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("Passwords for a single archive")
                Spacer()
                switch remembered {
                case nil:
                    ProgressView().controlSize(.small)
                case .failure(let e):
                    Text(String(describing: e)).foregroundStyle(.secondary)
                case .success(0):
                    Text("None").foregroundStyle(.secondary)
                case .success(let n):
                    Text("\(n) archives").foregroundStyle(.secondary)
                    Button("Forget All…") { confirmingForget = true }
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 38)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .padding(20)
        .onAppear(perform: reload)
        .onDisappear {
            shown = []
            unlocked = false
        }
        .sheet(item: $editing) { e in
            PasswordEntryEditor(entry: e.entry, others: entries.filter { $0.id != e.entry?.id }.map(\.password)) { entry in
                change { list in
                    if let i = list.firstIndex(where: { $0.id == entry.id }) { list[i] = entry } else { list.append(entry) }
                }
                selected = entry.id
            }
        }
        .confirmationDialog(deleting.map { String(localized: "Delete the password \(Format.quoted($0.title))?") } ?? "",
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { e in
            Button("Delete", role: .destructive) { change { $0.removeAll { $0.id == e.id } } }
        }
        .confirmationDialog("Forget all remembered passwords?", isPresented: $confirmingForget) {
            Button("Forget All", role: .destructive) {
                do {
                    try PasswordStore.forgetAll()
                    remembered = Result { try PasswordStore.count() }
                } catch {
                    remembered = .failure(error)
                }
            }
        } message: {
            Text("You’ll need to enter them again the next time you open these archives.")
        }
        .alert("Can’t change the password book", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } }),
               presenting: failure) { _ in
        } message: { Text($0) }
    }

    private var entries: [PasswordBook.Entry] {
        guard case .success(let list) = book.entries else { return [] }
        return list
    }

    private var list: some View {
        VStack(spacing: 0) {
            if case .failure(let e) = book.entries {
                Text(String(describing: e))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selected) {
                    ForEach(entries) { row($0) }
                        .onMove { from, to in change { $0.move(fromOffsets: from, toOffset: to) } }
                }
                .listStyle(.plain)
                .contextMenu(forSelectionType: PasswordBook.Entry.ID.self) { ids in
                    if let e = entries.first(where: { ids.contains($0.id) }) {
                        Button("Edit…") { editing = Editing(entry: e) }
                        Button("Delete…") { deleting = e }
                    }
                } primaryAction: { ids in
                    if let e = entries.first(where: { ids.contains($0.id) }) { editing = Editing(entry: e) }
                }
                .onDeleteCommand { deleting = entries.first { $0.id == selected } }
            }
            Divider()
            HStack(spacing: 0) {
                Button { editing = Editing(entry: nil) } label: { barIcon("plus") }
                    .help("Add Password")
                    .accessibilityLabel("Add Password")
                Button { deleting = entries.first { $0.id == selected } } label: { barIcon("minus") }
                    .help("Delete Password")
                    .accessibilityLabel("Delete Password")
                    .disabled(!entries.contains { $0.id == selected })
                Spacer()
            }
            .buttonStyle(.borderless)
            .disabled({ if case .success = book.entries { false } else { true } }())
        }
        .frame(height: 230)
        .background(.background)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.separator))
    }

    private func barIcon(_ name: String) -> some View {
        Image(systemName: name).frame(width: 30, height: 26).contentShape(Rectangle())
    }

    private func row(_ e: PasswordBook.Entry) -> some View {
        let on = shown.contains(e.id)
        return HStack(spacing: 12) {
            Text(e.title)
                .foregroundStyle(e.note.isEmpty ? .secondary : .primary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: on ? e.password : "••••••••")
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { toggle(e) } label: {
                Image(systemName: on ? "eye.slash" : "eye").frame(width: 24, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(on ? "Hide Password" : "Show Password")
            .accessibilityLabel(on ? "Hide Password" : "Show Password")
        }
        .padding(.vertical, 3)
    }

    /// Shown only to who can unlock this Mac, asked once while the page is open.
    private func toggle(_ e: PasswordBook.Entry) {
        if shown.remove(e.id) != nil { return }
        if unlocked {
            shown.insert(e.id)
            return
        }
        LAContext().evaluatePolicy(.deviceOwnerAuthentication,
                                   localizedReason: String(localized: "show your passwords", comment: "Touch ID prompt, after “Oru is trying to”")) { ok, error in
            Task { @MainActor in
                if ok {
                    unlocked = true
                    shown.insert(e.id)
                } else if let error = error as? LAError, ![.userCancel, .systemCancel, .appCancel].contains(error.code) {
                    failure = error.localizedDescription
                }
            }
        }
    }

    private func change(_ edit: (inout [PasswordBook.Entry]) -> Void) {
        do {
            try book.change(edit)
        } catch {
            failure = String(describing: error)
        }
    }

    private func reload() {
        book.reload()
        remembered = Result { try PasswordStore.count() }
    }
}

extension PasswordBook.Entry {
    /// What it is called in lists and menus.
    var title: String { note.isEmpty ? String(localized: "No Note", comment: "A saved password without a note") : note }
}

/// 添加密码, and 编辑密码 of one already kept, whose password stays hidden.
private struct PasswordEntryEditor: View {
    let entry: PasswordBook.Entry?
    /// The other passwords of the book: each is kept once.
    let others: [String]
    let save: (PasswordBook.Entry) -> Void
    @State private var password: String
    @State private var note: String
    @Environment(\.dismiss) private var dismiss

    init(entry: PasswordBook.Entry?, others: [String], save: @escaping (PasswordBook.Entry) -> Void) {
        self.entry = entry
        self.others = others
        self.save = save
        _password = State(initialValue: entry?.password ?? "")
        _note = State(initialValue: entry?.note ?? "")
    }

    private var repeated: Bool { others.contains(password) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(entry == nil ? "Add Password" : "Edit Password").font(.headline)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text("Password").gridColumnAlignment(.trailing)
                    Group {
                        if entry == nil {
                            TextField("Password", text: $password)
                        } else {
                            SecureField("Password", text: $password)
                        }
                    }
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                }
                GridRow {
                    Text("Note")
                    TextField("Note", text: $note)
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                }
            }
            if repeated {
                Text("This password is already in the password book")
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(entry == nil ? "Add" : "Save") {
                    save(PasswordBook.Entry(id: entry?.id ?? UUID(), note: note.trimmingCharacters(in: .whitespaces), password: password))
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(password.isEmpty || repeated)
            }
        }
        .font(.system(size: 13))
        .padding(20)
        .frame(width: 360)
    }
}

/// The key beside a new password's field: fills in one from 密码本.
struct PasswordBookMenu: View {
    /// 生成密码, where one can be made up.
    var generate: (() -> Void)?
    let choose: (String) -> Void
    @ObservedObject private var book = PasswordBook.shared

    var body: some View {
        Menu {
            if let generate {
                Button("Generate Password", action: generate)
                Divider()
            }
            switch book.entries {
            case nil: EmptyView()
            case .failure(let e): Text(String(describing: e))
            case .success(let list):
                ForEach(list) { e in Button(e.title) { choose(e.password) } }
            }
            Divider()
            Button("Manage Passwords…") {
                AppDelegate.shared.showSettings(tab: "passwords")
            }
        } label: {
            Image(systemName: "key")
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Choose from Password Book")
        .accessibilityLabel("Choose from Password Book")
        .onAppear { book.reload() }
    }
}
