import SwiftUI

/// 设置密码 / 更改密码 for the whole archive (prototype
/// LayoutPassword.dc.html). Nothing is written here: the window records
/// the choice as an edit, which 存储 writes.
struct PasswordSheet: View {
    let name: String
    /// The archive has a password, or will once saved.
    let changing: Bool
    /// ZIP offers a choice of encryption; 7z can encrypt the names too.
    let isZip: Bool
    let onSet: (UpdateRequest.Protection) -> Void
    /// 去掉密码, when there is one to take away.
    let onRemove: (() -> Void)?
    let onCancel: () -> Void

    @State private var password = ""
    @State private var verify = ""
    @State private var encryption: CompressRequest.Encryption
    @State private var encryptNames: Bool

    /// `encryption` and `encryptNames` start as the archive has them (or as
    /// last chosen), so a new password never weakens them unnoticed.
    init(name: String, changing: Bool, isZip: Bool, encryption: CompressRequest.Encryption, encryptNames: Bool,
         onSet: @escaping (UpdateRequest.Protection) -> Void, onRemove: (() -> Void)?, onCancel: @escaping () -> Void) {
        self.name = name
        self.changing = changing
        self.isZip = isZip
        self.onSet = onSet
        self.onRemove = onRemove
        self.onCancel = onCancel
        _encryption = State(initialValue: encryption)
        _encryptNames = State(initialValue: encryptNames)
    }

    private var mismatch: Bool { !verify.isEmpty && verify != password }
    private var valid: Bool { !password.isEmpty && verify == password }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(changing ? "Change the Password for \(Format.quoted(name))" : "Set a Password for \(Format.quoted(name))")
                    .font(.system(size: 15, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text("When you save, every file in the archive is encrypted with the new password.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text(changing ? "New Password" : "Password").gridColumnAlignment(.trailing)
                    HStack(spacing: 8) {
                        SecureField(changing ? "New Password" : "Password", text: $password)
                            .textFieldStyle(.roundedBorder)
                            .labelsHidden()
                        PasswordBookMenu {
                            password = $0
                            verify = $0
                        }
                    }
                }
                GridRow {
                    Text("Verify")
                    SecureField("Verify", text: $verify)
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                }
                if isZip {
                    GridRow {
                        Text("Encryption")
                        Picker("Encryption", selection: $encryption) {
                            Text("Standard (opens with Windows’ built-in tool)").tag(CompressRequest.Encryption.standard)
                            Text("AES-256 (more secure)").tag(CompressRequest.Encryption.aes256)
                        }
                        .pickerStyle(.radioGroup)
                        .labelsHidden()
                    }
                } else {
                    GridRow {
                        Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                        Toggle("Encrypt file names", isOn: $encryptNames).toggleStyle(.checkbox)
                    }
                }
            }
            .font(.system(size: 13))
            // Its place is kept: the sheet does not change size.
            Text("The passwords don’t match")
                .font(.system(size: 12))
                .foregroundStyle(.red)
                .opacity(mismatch ? 1 : 0)
                .accessibilityHidden(!mismatch)
            HStack(spacing: 8) {
                if let onRemove {
                    Button("Remove Password", role: .destructive, action: onRemove)
                }
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(changing ? "Change" : "Set") {
                    onSet(UpdateRequest.Protection(password: password, encryption: isZip ? encryption : nil,
                                                   encryptNames: !isZip && encryptNames))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!valid)
            }
        }
        .padding(EdgeInsets(top: 22, leading: 24, bottom: 20, trailing: 24))
        .frame(width: 420)
    }
}
