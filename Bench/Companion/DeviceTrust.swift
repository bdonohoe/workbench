import BenchKit
import CryptoKit
import Foundation
import Observation
import Security

/// The Mac's own long-lived signing key for the device handshake. Kept in
/// the keychain, made the first time it's needed. Debug builds and copies
/// with their own support folder keep a key of their own, so a test copy
/// never answers as the real Mac.
enum MacDeviceKey {
    static func loadOrMake(support: URL = BenchPaths.support) -> P256.Signing.PrivateKey {
        #if DEBUG
        let account = "device-key debug \(support.path)"
        #else
        let account = "device-key" + (BenchPaths.instanceSuffix.map { " (\($0))" } ?? "")
        #endif
        let service = "Workbench companion"
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service,
                                    kSecAttrAccount as String: account,
                                    kSecReturnData as String: true]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
           let key = try? P256.Signing.PrivateKey(rawRepresentation: data) {
            return key
        }
        // A file beside the token, for a Mac whose keychain won't take it.
        let file = support.appendingPathComponent("companion-device-key")
        if let data = try? Data(contentsOf: file), let key = try? P256.Signing.PrivateKey(rawRepresentation: data) {
            return key
        }
        let key = P256.Signing.PrivateKey()
        let add: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: service,
                                  kSecAttrAccount as String: account,
                                  kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                                  kSecValueData as String: key.rawRepresentation]
        if SecItemAdd(add as CFDictionary, nil) != errSecSuccess {
            try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: file.path, contents: key.rawRepresentation,
                                           attributes: [.posixPermissions: 0o600])
        }
        return key
    }
}

/// The devices paired with this Mac by their own keys: the new iPhone and
/// iPad app. Each can be removed on its own.
@Observable
final class DeviceRegistry {
    private(set) var devices: [PairedDevice] = []
    @ObservationIgnored private let file: URL

    init(support: URL = BenchPaths.support) {
        file = support.appendingPathComponent("paired-devices.json")
        if let data = try? Data(contentsOf: file),
           let saved = try? CompanionCoding.decoder.decode([PairedDevice].self, from: data) {
            devices = saved
        }
    }

    func publicKey(of id: String) -> Data? { devices.first { $0.id == id }?.publicKey }

    func name(of id: String) -> String? { devices.first { $0.id == id }?.name }

    func add(id: String, name: String, publicKey: Data) {
        if let index = devices.firstIndex(where: { $0.id == id }) {
            devices[index].name = name
            devices[index].lastSeen = .now
        } else {
            devices.append(PairedDevice(id: id, name: name, publicKey: publicKey, added: .now, lastSeen: .now))
        }
        save()
    }

    func remove(_ id: String) {
        devices.removeAll { $0.id == id }
        save()
    }

    /// Notes that a device connected. Saved at most every few minutes.
    func seen(_ id: String) {
        guard let index = devices.firstIndex(where: { $0.id == id }) else { return }
        let last = devices[index].lastSeen ?? .distantPast
        devices[index].lastSeen = .now
        if Date.now.timeIntervalSince(last) > 300 { save() }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? CompanionCoding.encoder.encode(devices) else { return }
        try? data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

/// The one-time codes in the new pairing QR code. A code works once and
/// for two minutes; Settings makes a new one when it runs out.
@Observable
final class PairingOffers {
    static let lifetime: TimeInterval = 120

    private(set) var code: String = ""
    private(set) var expires: Date = .distantPast
    @ObservationIgnored private var used: Set<String> = []

    /// The current code, made fresh if it's used or about to run out.
    @discardableResult
    func current(now: Date = .now) -> String {
        if code.isEmpty || used.contains(code) || expires.timeIntervalSince(now) < 10 {
            code = Self.makeCode()
            expires = now.addingTimeInterval(Self.lifetime)
        }
        return code
    }

    /// Uses up a code. False for a wrong, used or expired one.
    func redeem(_ candidate: String, now: Date = .now) -> Bool {
        guard !code.isEmpty, !used.contains(code), now < expires, constantTimeEquals(candidate, code) else { return false }
        used.insert(code)
        code = ""
        return true
    }

    static func makeCode() -> String {
        var bytes = [UInt8](repeating: 0, count: 12)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URLEncoded
    }
}

/// Receipts for the commands devices sent, by command id, so a command
/// that arrives twice (a retry after a dropped connection) is applied once.
/// Kept on disk for a week, so it holds across a restart of the Mac app.
final class CommandLedger {
    private var receipts: [String: SyncReceipt] = [:]
    private let file: URL
    private var saveScheduled = false
    static let keeps = 2000
    static let keepsFor: TimeInterval = 7 * 24 * 3600

    init(support: URL = BenchPaths.support) {
        file = support.appendingPathComponent("command-receipts.json")
        if let data = try? Data(contentsOf: file),
           let saved = try? CompanionCoding.decoder.decode([String: SyncReceipt].self, from: data) {
            let cutoff = Date.now.addingTimeInterval(-Self.keepsFor)
            receipts = saved.filter { $0.value.at > cutoff }
        }
    }

    func receipt(for id: String) -> SyncReceipt? { receipts[id] }

    func record(_ receipt: SyncReceipt) {
        receipts[receipt.id] = receipt
        if receipts.count > Self.keeps {
            for old in receipts.values.sorted(by: { $0.at < $1.at }).prefix(receipts.count - Self.keeps) {
                receipts[old.id] = nil
            }
        }
        scheduleSave()
    }

    private func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            saveScheduled = false
            guard let data = try? CompanionCoding.encoder.encode(receipts) else { return }
            try? data.write(to: file, options: .atomic)
        }
    }
}

/// What the new pairing QR code carries: how to reach the Mac, its key's
/// fingerprint, and a one-time code. No long-lived secret.
struct EnrollOffer {
    var host: String
    var mac: String?
    var certificate: String?
    var key: String
    var code: String
    var macName: String

    var url: URL? {
        var parts = URLComponents()
        parts.scheme = "bench"
        parts.host = "enroll"
        var items = [URLQueryItem(name: "host", value: host), URLQueryItem(name: "key", value: key),
                     URLQueryItem(name: "code", value: code), URLQueryItem(name: "name", value: macName)]
        if let mac { items.append(URLQueryItem(name: "mac", value: mac)) }
        if let certificate { items.append(URLQueryItem(name: "fp", value: certificate)) }
        parts.queryItems = items
        return parts.url
    }
}
