import Foundation
import Security

/// Errors from the secret store. Carries only an `OSStatus` code — never a
/// credential value — so an error description is safe to print or log.
public enum SecretStoreError: Error, LocalizedError {
    case keychain(OSStatus)
    /// A stored item could not be read back as UTF-8 text.
    case undecodableItem

    public var errorDescription: String? {
        switch self {
        case .keychain(let status):
            return "Keychain operation failed (OSStatus \(status))."
        case .undecodableItem:
            return "Keychain item is not readable text."
        }
    }
}

/// Where a device password comes from. Implementations must never include a
/// credential value in an error, a log line, or a description.
public protocol SecretStore: Sendable {
    /// Returns the stored secret for `deviceId`, or `nil` if none is set.
    func password(for deviceId: String) throws -> String?
    /// Stores (or replaces) the secret for `deviceId`.
    func setPassword(_ secret: String, for deviceId: String) throws
    /// Removes the secret for `deviceId`. Deleting an absent secret succeeds.
    func deletePassword(for deviceId: String) throws
}

// MARK: - Keychain

/// Generic-password Keychain store.
///
/// Attributes: service `io.github.pom11.vigil`, account = device id,
/// `kSecAttrSynchronizable = false` (secrets never leave this machine).
public struct KeychainSecretStore: SecretStore {
    public static let service = "io.github.pom11.vigil"

    public init() {}

    private func baseQuery(for deviceId: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: deviceId,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    public func password(for deviceId: String) throws -> String? {
        var query = baseQuery(for: deviceId)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data,
                  let value = String(data: data, encoding: .utf8) else {
                throw SecretStoreError.undecodableItem
            }
            return value
        case errSecItemNotFound:
            return nil
        default:
            throw SecretStoreError.keychain(status)
        }
    }

    public func setPassword(_ secret: String, for deviceId: String) throws {
        let data = Data(secret.utf8)
        let query = baseQuery(for: deviceId)
        let attributes: [String: Any] = [kSecValueData as String: data]
        let update = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else {
            throw SecretStoreError.keychain(update)
        }
        var add = query
        add[kSecValueData as String] = data
        let insert = SecItemAdd(add as CFDictionary, nil)
        guard insert == errSecSuccess else {
            throw SecretStoreError.keychain(insert)
        }
    }

    public func deletePassword(for deviceId: String) throws {
        let status = SecItemDelete(baseQuery(for: deviceId) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecretStoreError.keychain(status)
        }
    }
}

// MARK: - Environment override

/// Reads `VIGIL_PASSWORD_<ID>` (device id upper-cased, `-` mapped to `_`)
/// first, and delegates to the wrapped store when that variable is unset.
/// An empty variable value is treated as unset (falls through).
public struct EnvSecretStore: SecretStore {
    private let wrapped: any SecretStore

    public init(wrapping wrapped: any SecretStore) {
        self.wrapped = wrapped
    }

    /// Maps a device id to its environment variable name,
    /// e.g. `nvr-1` → `VIGIL_PASSWORD_NVR_1`.
    public static func envKey(for deviceId: String) -> String {
        "VIGIL_PASSWORD_" + deviceId.uppercased().replacingOccurrences(of: "-", with: "_")
    }

    public func password(for deviceId: String) throws -> String? {
        let key = Self.envKey(for: deviceId)
        if let value = ProcessInfo.processInfo.environment[key], !value.isEmpty {
            return value
        }
        return try wrapped.password(for: deviceId)
    }

    public func setPassword(_ secret: String, for deviceId: String) throws {
        try wrapped.setPassword(secret, for: deviceId)
    }

    public func deletePassword(for deviceId: String) throws {
        try wrapped.deletePassword(for: deviceId)
    }
}

// MARK: - Memory

/// In-memory store for tests and dry runs. Thread-safe via `NSLock`.
public final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: String] = [:]

    public init() {}

    public func password(for deviceId: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return entries[deviceId]
    }

    public func setPassword(_ secret: String, for deviceId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        entries[deviceId] = secret
    }

    public func deletePassword(for deviceId: String) throws {
        lock.lock()
        defer { lock.unlock() }
        entries[deviceId] = nil
    }
}
