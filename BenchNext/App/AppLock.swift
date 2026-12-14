import LocalAuthentication
import SwiftUI
import UserNotifications

/// Optional Face ID before the app opens, and a blank card in the app
/// switcher while it's on, so code on screen isn't left in a snapshot.
@MainActor
@Observable
final class AppLock {
    var isEnabled = UserDefaults.standard.bool(forKey: "appLock") {
        didSet { UserDefaults.standard.set(isEnabled, forKey: "appLock") }
    }
    /// Face ID before pushing, bypassing permissions or discarding work.
    var guardsActions = UserDefaults.standard.bool(forKey: "guardActions") {
        didSet { UserDefaults.standard.set(guardsActions, forKey: "guardActions") }
    }
    private(set) var isLocked: Bool
    private(set) var isHidden = false
    @ObservationIgnored private var leftAt: Date?

    init() {
        isLocked = UserDefaults.standard.bool(forKey: "appLock")
    }

    var isCovered: Bool { isEnabled && (isLocked || isHidden) }

    func wentToBackground() {
        isHidden = true
        leftAt = .now
    }

    func becameActive() {
        isHidden = false
        // A quick trip to another app doesn't ask again.
        if isEnabled, let leftAt, Date.now.timeIntervalSince(leftAt) > 60 { isLocked = true }
        if isLocked { unlock() }
    }

    func unlock() {
        Task {
            if await Self.check(reason: "Unlock Workbench") { isLocked = false }
        }
    }

    /// Asks for Face ID (or the passcode) when guarding actions is on.
    func confirm(_ reason: String) async -> Bool {
        guard guardsActions else { return true }
        return await Self.check(reason: reason)
    }

    static func check(reason: String) async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return true }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}

struct LockCover: View {
    @Environment(AppLock.self) private var lock
    @Environment(\.companionPalette) private var palette

    var body: some View {
        ZStack {
            palette.canvas.ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "lock.fill").font(.system(size: 36)).foregroundStyle(palette.inkMuted)
                Text("Workbench is locked").font(DK.display(20)).foregroundStyle(palette.ink)
                if lock.isLocked && !lock.isHidden {
                    Button("Unlock") { lock.unlock() }
                        .buttonStyle(PrimaryButtonStyle())
                        .frame(maxWidth: 220)
                }
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    @MainActor static var model: AppModel?
    @MainActor static var router: Router?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        NotificationActions.register()
        return true
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        await NotificationActions.handle(response)
    }
}
