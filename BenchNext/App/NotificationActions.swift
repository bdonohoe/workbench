import BackgroundTasks
import BenchKit
import Foundation
import UIKit
import UserNotifications

/// Notifications this app posts itself: after a background refresh finds a
/// session that needs you. Allow, Deny and Reply on them go through the
/// outbox, bound to the request the notification showed.
enum NotificationActions {
    static let requestCategory = "request"
    static let doneCategory = "done"
    static let refreshTask = (Bundle.main.bundleIdentifier ?? "BenchNext") + ".refresh"

    static func register() {
        let allow = UNNotificationAction(identifier: "allow", title: "Allow", options: [.authenticationRequired])
        let deny = UNNotificationAction(identifier: "deny", title: "Deny", options: [.destructive])
        let reply = UNTextInputNotificationAction(identifier: "reply", title: "Reply", options: [.authenticationRequired],
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Message")
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: requestCategory, actions: [allow, deny, reply], intentIdentifiers: []),
            UNNotificationCategory(identifier: doneCategory, actions: [reply], intentIdentifiers: []),
        ])
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshTask, using: nil) { task in
            Task { @MainActor in
                await refresh()
                task.setTaskCompleted(success: true)
            }
            task.expirationHandler = {}
        }
    }

    static func requestPermission() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: refreshTask)
        request.earliestBeginDate = .now.addingTimeInterval(15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// Connects briefly in the background, brings the store up to date,
    /// and tells you about anything that started needing you.
    @MainActor
    static func refresh() async {
        defer { scheduleRefresh() }
        guard let model = AppDelegate.model else { return }
        let before = Dictionary(model.allSessions.map { ($0.id, $0.session.activity) }, uniquingKeysWith: { a, _ in a })
        for mac in model.macs { mac.connection.start() }
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(250))
            if model.macs.allSatisfy({ $0.isConnected && $0.updated.map { Date.now.timeIntervalSince($0) < 5 } == true }) { break }
        }
        try? await Task.sleep(for: .seconds(1))
        for ref in model.allSessions {
            let was = before[ref.id]
            if ref.session.activity == .waiting, was != .waiting { await post(ref) }
            if ref.session.activity == .done, was == .working || was == .remoteWorking { await post(ref) }
        }
        GlanceFeed.update(model, force: true)
        let foreground = UIApplication.shared.applicationState == .active
        for mac in model.macs {
            mac.saveNow()
            if !foreground { mac.connection.stop() }
        }
        model.database.flush()
    }

    @MainActor
    static func post(_ ref: SessionRef) async {
        let content = UNMutableNotificationContent()
        let isRequest = ref.session.activity == .waiting
        content.title = ref.project.name
        content.subtitle = ref.session.title
        content.body = isRequest ? (ref.session.question ?? ref.session.command ?? "Claude needs you.")
                                 : (ref.session.summary ?? "Claude finished.")
        content.categoryIdentifier = isRequest && ref.session.isAllowOrDeny ? requestCategory : doneCategory
        content.threadIdentifier = ref.session.id.uuidString
        content.interruptionLevel = isRequest ? .timeSensitive : .active
        content.sound = .default
        content.userInfo = ["mac": ref.mac, "session": ref.session.id.uuidString, "request": ref.session.requestID ?? ""]
        let request = UNNotificationRequest(identifier: "\(ref.session.id)-\(ref.session.requestID ?? "done")", content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    @MainActor
    static func handle(_ response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard let model = AppDelegate.model, let macID = info["mac"] as? String, let mac = model.mac(macID),
              let session = (info["session"] as? String).flatMap(UUID.init(uuidString:)) else { return }
        let request = info["request"] as? String ?? ""
        switch response.actionIdentifier {
        case "allow", "deny":
            mac.perform(.answer(sessionID: session, requestID: request, allow: response.actionIdentifier == "allow"), chat: session)
            await deliver(mac)
        case "reply":
            guard let text = (response as? UNTextInputNotificationResponse)?.userText, !text.isEmpty else { return }
            mac.perform(.reply(sessionID: session, text: text), chat: session, text: text)
            await deliver(mac)
        default:
            AppDelegate.router?.open(.session(mac: macID, id: session), fromOutside: true)
        }
    }

    /// Sends what's waiting, when the app isn't open, and waits for the
    /// receipts.
    @MainActor
    static func deliver(_ mac: MacState) async {
        let wasConnected = mac.isConnected
        mac.connection.start()
        for _ in 0..<80 {
            if mac.pendingCommands().isEmpty { break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        mac.database.flush()
        if !wasConnected, UIApplication.shared.applicationState != .active { mac.connection.stop() }
    }
}

