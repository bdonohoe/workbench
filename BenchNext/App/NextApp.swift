import BenchKit
import SwiftUI

@main
struct NextApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model: AppModel
    @State private var router = Router()
    @State private var lock = AppLock()
    @Environment(\.scenePhase) private var phase

    init() {
        let environment = ProcessInfo.processInfo.environment
        let model = AppModel(demo: environment["BENCH_DEMO"] == "1")
        _model = State(initialValue: model)
        AppDelegate.model = model
        GlanceActions.answer = { macID, session, request, allow in
            guard let mac = model.mac(macID) else { return }
            mac.perform(.answer(sessionID: session, requestID: request, allow: allow), chat: session)
            await NotificationActions.deliver(mac)
            GlanceFeed.update(model, force: true)
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .environment(router)
                .environment(lock)
                .environment(\.companionPalette, model.appearance.palette)
                .tint(model.appearance.palette.accent)
                .preferredColorScheme(model.appearance.colorScheme)
                .onOpenURL { url in router.open(url: url) }
                .task {
                    AppDelegate.router = router
                    #if DEBUG
                    if let tab = ProcessInfo.processInfo.environment["BENCH_TAB"].flatMap(AppTab.init(rawValue:)) {
                        router.tab = tab
                    }
                    if let link = ProcessInfo.processInfo.environment["BENCH_OPEN_URL"].flatMap(URL.init(string:)) {
                        try? await Task.sleep(for: .milliseconds(800))
                        router.open(url: link)
                    }
                    if let pair = ProcessInfo.processInfo.environment["BENCH_PAIR_URL"].flatMap(URL.init(string:)), !model.isPaired {
                        _ = try? await model.pair(pair)
                    }
                    #endif
                }
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Task") { router.newTask = Router.NewTaskRequest() }
                    .keyboardShortcut("n", modifiers: .command)
            }
            CommandMenu("Go") {
                Button("Projects") { router.tab = .home }.keyboardShortcut("1", modifiers: .command)
                Button("Today") { router.tab = .today }.keyboardShortcut("2", modifiers: .command)
                Button("Settings") { router.tab = .settings }.keyboardShortcut(",", modifiers: .command)
                Button("Search") { router.tab = .search }.keyboardShortcut("f", modifiers: .command)
            }
        }
        .onChange(of: phase) { _, phase in
            switch phase {
            case .active:
                model.becameActive()
                lock.becameActive()
                GlanceFeed.update(model, force: true)
            case .background:
                GlanceFeed.update(model, force: true)
                model.resignedActive()
                lock.wentToBackground()
            default:
                break
            }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(Router.self) private var router
    @Environment(AppLock.self) private var lock
    @Environment(\.companionPalette) private var palette

    var body: some View {
        ZStack {
            if model.isPaired {
                AppTabs()
            } else {
                WelcomeView()
            }
            if lock.isCovered {
                LockCover()
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: lock.isCovered)
        .animation(.default, value: model.isPaired)
        .onChange(of: GlanceFeed.signature(model), initial: true) { GlanceFeed.update(model) }
    }
}

struct AppTabs: View {
    @Environment(AppModel.self) private var model
    @Environment(Router.self) private var router
    @Environment(\.companionPalette) private var palette
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        @Bindable var router = router
        TabView(selection: $router.tab) {
            Tab("Projects", systemImage: "square.grid.2x2", value: AppTab.home) {
                NavigationStack(path: $router.home) {
                    HomeView().routes()
                }
            }
            .badge(needsYouCount)
            Tab("Today", systemImage: "calendar.day.timeline.left", value: AppTab.today) {
                NavigationStack(path: $router.today) {
                    TodayView().routes()
                }
            }
            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                NavigationStack(path: $router.settings) {
                    SettingsView().routes()
                }
            }
            Tab(value: AppTab.search, role: .search) {
                NavigationStack(path: $router.search) {
                    SearchView().routes()
                }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewBottomAccessory(isEnabled: router.showsCaptureBar) {
            CaptureBar()
        }
        .sheet(item: $router.newTask) { request in
            NewTaskSheet(request: request)
        }
    }

    private var needsYouCount: Int {
        model.allSessions.filter { $0.session.activity == .waiting || $0.session.activity == .attention }.count
    }
}

/// The field under every tab for starting work: tap to type, hold to talk.
struct CaptureBar: View {
    @Environment(Router.self) private var router
    @Environment(\.companionPalette) private var palette

    var body: some View {
        Button {
            router.newTask = .init()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "plus.circle.fill").foregroundStyle(palette.accent)
                Text("New task").foregroundStyle(palette.inkMuted)
                Spacer()
                Image(systemName: "mic").foregroundStyle(palette.inkMuted)
            }
            .padding(.horizontal, 16)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("New task")
    }
}

extension View {
    /// Every pushed screen.
    func routes() -> some View {
        navigationDestination(for: Route.self) { route in
            // A new identity per route, so one session's state never
            // carries over to the next.
            RouteView(route: route).id(route)
        }
    }
}

struct RouteView: View {
    let route: Route
    @Environment(AppModel.self) private var model

    var body: some View {
        switch route {
        case .project(let mac, let id): macView(mac) { ProjectPage(mac: $0, projectID: id) }
        case .session(let mac, let id): macView(mac) { SessionScreen(mac: $0, sessionID: id) }
        case .changes(let mac, let project): macView(mac) { ChangesScreen(mac: $0, projectID: project) }
        case .diff(let mac, let project, let change): macView(mac) { DiffScreen(mac: $0, projectID: project, change: change) }
        case .commit(let mac, let project, let hash): macView(mac) { CommitScreen(mac: $0, projectID: project, hash: hash) }
        case .files(let mac, let project): macView(mac) { FilesScreen(mac: $0, projectID: project) }
        case .file(let mac, let project, let path): macView(mac) { FileScreen(mac: $0, projectID: project, path: path) }
        case .artifacts(let mac, let project): macView(mac) { ArtifactsScreen(mac: $0, projectID: project) }
        case .pastSessions(let mac, let project): macView(mac) { PastSessionsScreen(mac: $0, projectID: project) }
        case .mac(let id): macView(id) { MacSettingsScreen(mac: $0) }
        }
    }

    @ViewBuilder
    private func macView<Content: View>(_ id: String, @ViewBuilder content: (MacState) -> Content) -> some View {
        if let mac = model.mac(id) {
            content(mac)
        } else {
            EmptyMessage(symbol: "desktopcomputer.trianglebadge.exclamationmark", title: "That Mac isn't paired",
                         detail: "Pair it again in Settings to see this.")
        }
    }
}
