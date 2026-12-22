import SwiftUI

/// A preset's name and icon: for a new one, and to change one in Settings.
struct PresetEditor: View {
    let title: String
    @State var name: String
    @State var symbol: String
    let save: (_ name: String, _ symbol: String) -> Void
    @Environment(\.dismiss) private var dismiss

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 24)
                TextField("Name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
            }
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(34), spacing: 4), count: 7), spacing: 4) {
                ForEach(CompressPreset.symbols, id: \.self) { s in
                    let on = s == symbol
                    Button { symbol = s } label: {
                        Image(systemName: s)
                            .font(.system(size: 14))
                            .foregroundStyle(on ? Color.accentColor : .secondary)
                            .frame(width: 34, height: 30)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(on ? Color.accentColor.opacity(0.12) : .clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    save(trimmed, symbol)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(trimmed.isEmpty)
            }
        }
        .font(.system(size: 13))
        .padding(16)
        .frame(width: 294)
    }
}
