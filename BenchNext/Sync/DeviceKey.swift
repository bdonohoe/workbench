import BenchKit
import CryptoKit
import Foundation
import Security

/// This device's own key, which each Mac knows it by. On a phone it lives
/// in the Secure Enclave and can't be copied off, even from a backup; the
/// keychain only holds a handle to it. The simulator has no enclave, so
/// there it's an ordinary key in the keychain.
nonisolated struct DeviceKey: DeviceSigner, @unchecked Sendable {
    private enum Backing {
        case enclave(SecureEnclave.P256.Signing.PrivateKey)
        case software(P256.Signing.PrivateKey)
    }

    private let backing: Backing

    var publicKey: Data {
        switch backing {
        case .enclave(let key): key.publicKey.x963Representation
        case .software(let key): key.publicKey.x963Representation
        }
    }

    func sign(_ data: Data) throws -> Data {
        switch backing {
        case .enclave(let key): try key.signature(for: data).rawRepresentation
        case .software(let key): try key.signature(for: data).rawRepresentation
        }
    }

    private static let account = "device-key"
    private static let service = "Workbench device"

    /// The key, made the first time.
    static func load() -> DeviceKey {
        if let stored = read() {
            if SecureEnclave.isAvailable, let key = try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: stored) {
                return DeviceKey(backing: .enclave(key))
            }
            if let key = try? P256.Signing.PrivateKey(rawRepresentation: stored) {
                return DeviceKey(backing: .software(key))
            }
        }
        if SecureEnclave.isAvailable, let key = try? SecureEnclave.P256.Signing.PrivateKey() {
            store(key.dataRepresentation)
            return DeviceKey(backing: .enclave(key))
        }
        let key = P256.Signing.PrivateKey()
        store(key.rawRepresentation)
        return DeviceKey(backing: .software(key))
    }

    private static func read() -> Data? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account, kSecReturnData as String: true]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private static func store(_ data: Data) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        // Readable after the first unlock, so notifications and background
        // refresh can connect; never moved to another device.
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}
