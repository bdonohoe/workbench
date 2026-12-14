import BenchKit
import Foundation
import Security

/// The Macs the 1.x app was paired with, so moving to 2.0 doesn't mean
/// scanning every code again.
///
/// 1.x keeps them in one keychain item. When 2.0 replaces it under the
/// same bundle id, that item is simply ours. While the two ship side by
/// side, this app's entitlements list the 1.x keychain group, so it can
/// read the item from there. Either way a Mac accepts the old pairing's
/// token in place of a scanned code, and this device gets its own key.
enum OldAppPairings {
    struct OldMac: Hashable {
        var info: PairingInfo
        /// What the Mac called itself, when 1.x had heard.
        var name: String
    }

    private struct Saved: Codable {
        var macs: [PairingInfo]
        var selected: String?
        var names: [String: String]
    }

    private static let account = "me.birchtree.BenchPhone.macs"
    private static let handledKey = "oldApp.handledHosts"

    /// The 1.x app's Macs, the one it was showing first.
    static func load() -> [OldMac] {
        #if DEBUG
        // For testing without the old app: bench://pair links, separated by spaces.
        if let text = ProcessInfo.processInfo.environment["BENCH_OLD_PAIR_URL"] {
            return text.split(separator: " ").compactMap { URL(string: String($0)).flatMap(PairingInfo.init(url:)) }
                .map { OldMac(info: $0, name: fallbackName($0.host)) }
        }
        #endif
        // No access group, so every group this app is in gets searched.
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data,
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return [] }
        let macs = saved.macs.sorted { a, _ in a.host == saved.selected }
        return macs.map { OldMac(info: $0, name: saved.names[$0.host] ?? fallbackName($0.host)) }
    }

    private static func fallbackName(_ host: String) -> String {
        host.hasSuffix(".local-only.workbench") ? "Your Mac" : String(host.split(separator: ".").first ?? "Your Mac")
    }

    /// Hosts that are finished with: moved over, or turned down by the Mac.
    static var handled: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: handledKey) ?? []) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: handledKey) }
    }

    /// Once 2.0 has taken the 1.x app's place and every Mac is across,
    /// the old item and its lasting secrets have no more use. Beside 1.x,
    /// the item is still that app's, so it stays.
    static func removeIfReplaced() {
        guard Bundle.main.bundleIdentifier?.hasSuffix(".BenchPhone") == true else { return }
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account] as CFDictionary)
    }
}

/// One Mac from the 1.x app on its way over.
struct OldMacMove: Identifiable, Hashable {
    enum State: Hashable {
        /// Not reached yet. Tried again each time the app opens.
        case waiting
        case moving
        case moved
        /// The Mac said no, which means its pairing code has changed.
        case needsCode
    }

    let host: String
    var name: String
    var state: State
    var id: String { host }
}
