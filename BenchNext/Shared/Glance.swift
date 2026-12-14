import AppIntents
import BenchKit
import Foundation
import Security

// Compiled into the app and its widget extension both: what the widgets
// show, and the buttons on them.

/// One session that needs you, as the widgets show it.
struct GlanceItem: Codable, Hashable, Identifiable, Sendable {
    var mac: String
    var session: UUID
    var project: String
    var title: String
    var text: String
    var requestID: String?
    var allowOrDeny: Bool
    var since: Date?
    var id: UUID { session }
}

/// What the app last saw across every Mac, for the Needs You widget.
struct GlanceSnapshot: Codable, Hashable, Sendable {
    var items: [GlanceItem]
    var working: Int
    var savedAt: Date = .now

    private static let account = "glance-snapshot"

    private static var match: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: NotificationKeys.accessGroup,
        ]
    }

    static func save(_ snapshot: GlanceSnapshot?) {
        SecItemDelete(match as CFDictionary)
        guard let snapshot, let data = try? JSONEncoder().encode(snapshot) else { return }
        var add = match
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    static func load() -> GlanceSnapshot? {
        var query = match
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return try? JSONDecoder().decode(GlanceSnapshot.self, from: data)
    }
}

/// Where the buttons' work happens. The app fills this in at launch; the
/// system runs these intents in the app's process, starting it in the
/// background when it has to.
enum GlanceActions {
    nonisolated(unsafe) static var answer: (@MainActor (_ mac: String, _ session: UUID, _ request: String, _ allow: Bool) async -> Void)?
}

/// Allow or Deny, from a widget or the Live Activity.
struct AnswerIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Answer a request"
    static let isDiscoverable = false

    @Parameter(title: "Mac") var mac: String
    @Parameter(title: "Session") var session: String
    @Parameter(title: "Request") var request: String
    @Parameter(title: "Allow") var allow: Bool

    init() {}

    init(mac: String, session: UUID, request: String, allow: Bool) {
        self.mac = mac
        self.session = session.uuidString
        self.request = request
        self.allow = allow
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let id = UUID(uuidString: session) else { return .result() }
        await GlanceActions.answer?(mac, id, request, allow)
        return .result()
    }
}
