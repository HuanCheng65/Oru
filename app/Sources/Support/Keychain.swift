import Foundation
import Security

/// The keychain as the password stores use it. A Debug build keeps the items
/// in memory instead: it is signed anew on every build, so the system would
/// ask the user for the keychain's password each time it ran.
enum Keychain {
    #if DEBUG
    private static let memory = Memory()

    static func copyMatching(_ query: [String: Any], _ out: inout AnyObject?) -> OSStatus { memory.copyMatching(query, &out) }
    static func add(_ item: [String: Any]) -> OSStatus { memory.add(item) }
    static func update(_ query: [String: Any], _ values: [String: Any]) -> OSStatus { memory.update(query, values) }
    static func delete(_ query: [String: Any]) -> OSStatus { memory.delete(query) }

    /// Generic passwords, matched by service and, when given, account.
    private final class Memory: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [[String: Any]] = []

        private func matches(_ query: [String: Any]) -> [Int] {
            items.indices.filter { i in
                [kSecAttrService, kSecAttrAccount].allSatisfy { key in
                    guard let wanted = query[key as String] as? String else { return true }
                    return items[i][key as String] as? String == wanted
                }
            }
        }

        func copyMatching(_ query: [String: Any], _ out: inout AnyObject?) -> OSStatus {
            lock.lock()
            defer { lock.unlock() }
            let found = matches(query).map { items[$0] }
            guard let first = found.first else { return errSecItemNotFound }
            if query[kSecReturnData as String] as? Bool == true {
                out = first[kSecValueData as String] as? NSData
            } else {
                out = found as NSArray
            }
            return errSecSuccess
        }

        func add(_ item: [String: Any]) -> OSStatus {
            lock.lock()
            defer { lock.unlock() }
            guard matches(item).isEmpty else { return errSecDuplicateItem }
            items.append(item)
            return errSecSuccess
        }

        func update(_ query: [String: Any], _ values: [String: Any]) -> OSStatus {
            lock.lock()
            defer { lock.unlock() }
            let found = matches(query)
            for i in found { items[i].merge(values) { $1 } }
            return found.isEmpty ? errSecItemNotFound : errSecSuccess
        }

        func delete(_ query: [String: Any]) -> OSStatus {
            lock.lock()
            defer { lock.unlock() }
            let found = matches(query)
            for i in found.reversed() { items.remove(at: i) }
            return found.isEmpty ? errSecItemNotFound : errSecSuccess
        }
    }
    #else
    static func copyMatching(_ query: [String: Any], _ out: inout AnyObject?) -> OSStatus { SecItemCopyMatching(query as CFDictionary, &out) }
    static func add(_ item: [String: Any]) -> OSStatus { SecItemAdd(item as CFDictionary, nil) }
    static func update(_ query: [String: Any], _ values: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, values as CFDictionary)
    }
    static func delete(_ query: [String: Any]) -> OSStatus { SecItemDelete(query as CFDictionary) }
    #endif
}
