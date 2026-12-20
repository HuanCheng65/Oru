import CryptoKit
import Foundation
import Security

/// 记住密码: archive passwords in the login keychain, found again by the
/// archive's content, not its path, so a renamed, moved or re-downloaded
/// copy still matches. Items are local to this Mac (not iCloud) and named
/// after the archive, so they can be found and removed in Keychain Access.
enum PasswordStore {
    private static let service: String = {
        #if DEBUG
        // The snapshot harness works on its own items, never the user's.
        if let s = ProcessInfo.processInfo.environment["PZ_KEYCHAIN_SERVICE"] { return s }
        #endif
        return "moe.rion.oru.archive-password"
    }()
    /// How much of the start of the file goes into the fingerprint, with
    /// its size: enough to tell archives apart without reading them whole.
    private static let sampled = 64 * 1024

    enum Failure: Error, CustomStringConvertible {
        case keychain(OSStatus)
        var description: String {
            switch self {
            case .keychain(let s):
                let text = SecCopyErrorMessageString(s, nil).map { $0 as String } ?? "OSStatus \(s)"
                return String(localized: "Keychain: \(text)")
            }
        }
    }

    /// SHA-256 of the file's size and first 64 KB, hex. For a split
    /// archive, the first volume's.
    static func fingerprint(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        // A read-only handle: closing it cannot lose anything.
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        let head = try handle.read(upToCount: sampled) ?? Data()
        var hash = SHA256()
        withUnsafeBytes(of: size.bigEndian) { hash.update(bufferPointer: $0) }
        hash.update(data: head)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The password remembered for this fingerprint, if any.
    static func password(for fingerprint: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: fingerprint,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else { throw Failure.keychain(status) }
        guard let pw = String(data: data, encoding: .utf8) else {
            throw Failure.keychain(errSecDecode)
        }
        return pw
    }

    /// Forgets the password remembered for this fingerprint, if any.
    static func forget(_ fingerprint: String) throws {
        let status = SecItemDelete([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: fingerprint,
        ] as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain(status) }
    }

    /// How many archives have a remembered password.
    static func count() throws -> Int {
        var out: AnyObject?
        let status = SecItemCopyMatching([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ] as CFDictionary, &out)
        if status == errSecItemNotFound { return 0 }
        guard status == errSecSuccess, let items = out as? [[String: Any]] else { throw Failure.keychain(status) }
        return items.count
    }

    /// Forgets every remembered password. A file-based keychain may delete
    /// only one match per call, so it repeats until none is left.
    static func forgetAll() throws {
        var status: OSStatus
        repeat {
            status = SecItemDelete([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
            ] as CFDictionary)
        } while status == errSecSuccess
        guard status == errSecItemNotFound else { throw Failure.keychain(status) }
    }

    /// Remembers `password`, replacing an earlier one for the same archive.
    static func save(_ password: String, for fingerprint: String, archiveName: String) throws {
        let match: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: fingerprint,
        ]
        let values: [String: Any] = [
            kSecValueData as String: Data(password.utf8),
            kSecAttrLabel as String: String(localized: "Oru: \(archiveName)", comment: "Keychain item name"),
        ]
        var status = SecItemUpdate(match as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(match.merging(values) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure.keychain(status) }
    }
}
