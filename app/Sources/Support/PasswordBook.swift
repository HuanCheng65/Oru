import Foundation
import Security

/// 密码本: passwords the user keeps to be tried on every encrypted archive.
/// All of them are one item of the login keychain, a JSON list in the order
/// shown, on this Mac only (not iCloud).
@MainActor
final class PasswordBook: ObservableObject {
    struct Entry: Codable, Identifiable, Equatable {
        var id = UUID()
        var note: String
        var password: String
    }

    static let shared = PasswordBook()

    /// As last read; nil before the first `reload`.
    @Published private(set) var entries: Result<[Entry], Error>?

    func reload() {
        entries = Result { try Self.read() }
    }

    /// Changes the list as the keychain has it now.
    func change(_ edit: (inout [Entry]) -> Void) throws {
        var list = try Self.read()
        edit(&list)
        try Self.write(list)
        entries = .success(list)
    }

    /// Adds `password`, unless it is there already.
    func add(_ password: String, note: String) throws {
        try change { list in
            guard !list.contains(where: { $0.password == password }) else { return }
            list.append(Entry(note: note, password: password))
        }
    }

    // MARK: - Keychain

    private nonisolated static let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "moe.rion.oru.password-book",
        kSecAttrAccount as String: "passwords",
    ]

    nonisolated static func read() throws -> [Entry] {
        var out: AnyObject?
        let status = Keychain.copyMatching(item.merging([kSecReturnData as String: true]) { $1 }, &out)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = out as? Data else { throw PasswordStore.Failure.keychain(status) }
        return try JSONDecoder().decode([Entry].self, from: data)
    }

    private nonisolated static func write(_ list: [Entry]) throws {
        let values: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(list),
            kSecAttrLabel as String: String(localized: "Oru: Password Book", comment: "Keychain item name"),
        ]
        var status = Keychain.update(item, values)
        if status == errSecItemNotFound {
            status = Keychain.add(item.merging(values) { $1 })
        }
        guard status == errSecSuccess else { throw PasswordStore.Failure.keychain(status) }
    }
}
