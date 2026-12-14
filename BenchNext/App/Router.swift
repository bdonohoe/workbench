import BenchKit
import Foundation
import Observation

enum AppTab: String, Hashable, Codable {
    case home, today, settings, search
}

/// Every screen that can be pushed, by what it shows rather than how it
/// was reached, so links from notifications, widgets and URLs land the
/// same way taps do.
enum Route: Hashable, Codable {
    case project(mac: String, id: UUID)
    case session(mac: String, id: UUID)
    case changes(mac: String, project: UUID)
    case diff(mac: String, project: UUID, change: FileChange)
    case commit(mac: String, project: UUID, hash: String)
    case files(mac: String, project: UUID)
    case file(mac: String, project: UUID, path: String)
    case artifacts(mac: String, project: UUID)
    case pastSessions(mac: String, project: UUID)
    case mac(id: String)
}

@MainActor
@Observable
final class Router {
    var tab: AppTab = .home { didSet { save() } }
    var home: [Route] = [] { didSet { save() } }
    var today: [Route] = [] { didSet { save() } }
    var settings: [Route] = []
    var search: [Route] = []
    /// The open tab's navigation path.
    var currentPath: [Route] {
        switch tab {
        case .home: home
        case .today: today
        case .settings: settings
        case .search: search
        }
    }

    /// The capture bar stays out of the way inside a session, which has
    /// its own message box.
    var showsCaptureBar: Bool {
        if case .session = currentPath.last { return false }
        return true
    }

    /// The new task sheet, open with this text.
    var newTask: NewTaskRequest?

    struct NewTaskRequest: Identifiable {
        let id = UUID()
        var text: String = ""
        var mac: String?
        var project: UUID?
    }

    private struct Saved: Codable {
        var tab: AppTab
        var home: [Route]
        var today: [Route]
    }

    @ObservationIgnored private var restoring = false

    init() {
        restoring = true
        if let data = UserDefaults.standard.data(forKey: "router"), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            tab = saved.tab
            home = saved.home
            today = saved.today
        }
        restoring = false
    }

    private func save() {
        guard !restoring else { return }
        let saved = Saved(tab: tab == .search || tab == .settings ? .home : tab, home: home, today: today)
        UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: "router")
    }

    /// Shows a screen: on top of the current tab, or from the Projects tab
    /// when it comes from outside the app.
    func open(_ route: Route, fromOutside: Bool = false) {
        if fromOutside || tab == .settings || tab == .search {
            tab = .home
            home = [route]
            return
        }
        switch tab {
        case .home: home.append(route)
        case .today: today.append(route)
        case .settings: settings.append(route)
        case .search: search.append(route)
        }
    }

    /// Shows several screens at once, the last on top: a session with its
    /// project behind it, so Back from the conversation lands on the
    /// project. Screens already at the top of the stack aren't repeated.
    func open(_ routes: [Route]) {
        var routes = routes[...]
        if let first = routes.first, routes.count > 1, currentPath.last == first { routes = routes.dropFirst() }
        for route in routes { open(route) }
    }

    /// `workbench-next://session/<mac>/<id>`, `…/project/<mac>/<id>`,
    /// `…/new?text=…`, `…/now`.
    func open(url: URL) {
        let parts = url.pathComponents.filter { $0 != "/" }
        switch url.host {
        case "session":
            if parts.count >= 2, let id = UUID(uuidString: parts[1]) { open(.session(mac: parts[0], id: id), fromOutside: true) }
        case "project":
            if parts.count >= 2, let id = UUID(uuidString: parts[1]) { open(.project(mac: parts[0], id: id), fromOutside: true) }
        case "new":
            let text = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "text" }?.value
            newTask = NewTaskRequest(text: text ?? "")
        case "now":
            tab = .home
            home = []
        case "today":
            tab = .today
        default:
            break
        }
    }

    /// Drops screens for things that no longer exist (a closed session).
    func prune(_ exists: (Route) -> Bool) {
        home = home.prefix { exists($0) }.map { $0 }
        today = today.prefix { exists($0) }.map { $0 }
    }
}
