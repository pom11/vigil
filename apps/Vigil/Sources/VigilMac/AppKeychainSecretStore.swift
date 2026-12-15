import Foundation
import Security
import VigilCore

/// The app's OWN generic-password store — 2.0b option C, the import flow.
///
/// Service is `io.github.pom11.vigil.mac`, deliberately NOT the CLI's
/// `KeychainSecretStore.service`: the 2.0b spike (docs/spikes/
/// 2026-12-14-keychain-sandbox.md) measured that a sandboxed app reading
/// CLI-written items gets a silent `errSecItemNotFound`, so a store that
/// pointed at the CLI's service would report "no password stored" for
/// passwords the CLI has. Absence must be a designed, visible state, and it
/// can only be honest when it is absence FROM THIS SERVICE.
///
/// This type is also the write-first law's only door (1.1): `StreamHub`
/// reads passwords from the `SecretStore` it was injected with, so wiring
/// the hub with THIS store means no connect can ever carry a password that
/// is not already an item here. There is no other path from a typed string
/// to the wire.
///
/// No `keychain-access-groups` entitlement exists or may be added (2.3
/// lesson: an unregistered group prefix kills the app at launch); an
/// app-owned service needs none.
struct AppKeychainSecretStore: SecretStore {
    static let service = "io.github.pom11.vigil.mac"

    init() {}

    private func baseQuery(for deviceId: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: deviceId,
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
    }

    func password(for deviceId: String) throws -> String? {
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

    func setPassword(_ secret: String, for deviceId: String) throws {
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

    func deletePassword(for deviceId: String) throws {
        let status = SecItemDelete(baseQuery(for: deviceId) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SecretStoreError.keychain(status)
        }
    }
}
