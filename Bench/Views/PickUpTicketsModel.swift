import BenchKit
import Foundation
import Observation

/// The Tickets page's state: the Linear tickets in the scope you chose,
/// the ones you ticked, and the cards you check before any agent starts.
@MainActor
@Observable
final class PickUpTicketsModel {
    enum Step { case choose, matching, review, starting }

    var step = Step.choose
    var isConnected = true
    var issues: [LinearIssue] = []
    /// Whose tickets the list shows. It's remembered between launches.
    private(set) var scope: LinearScope
    /// How the list is ordered. It's remembered between launches.
    private(set) var sort: LinearSort
    /// The teams you're on, for the scope's menu.
    var teams: [LinearTeam] = []
    /// True when Linear has more tickets in this scope than the list holds.
    var hasMore = false
    /// True until Linear has answered once.
    var isLoading = true
    /// Why Linear couldn't be asked.
    var loadProblem: String?
    /// Tickets that already have an agent, by identifier.
    var running: [String: UUID] = [:]
    /// The tickets you ticked, by identifier.
    var chosen: Set<String> = []
    var search = ""
    var tickets: [PickupTicket] = []
    var error: String?
    /// Why a ticket didn't start, by identifier.
    var startErrors: [String: String] = [:]
    var projects: [SplitProject] = []

    private var repos: [UUID: URL] = [:]
    /// Branches already in each project's repo.
    private var existing: [UUID: Set<String>] = [:]
    /// Projects whose branches are still being read.
    private var loading: Set<UUID> = []
    /// Bumped to drop a match whose answer is no longer wanted.
    private var generation = 0
    /// Bumped to drop a list asked for before the scope changed.
    private var loadGeneration = 0

    private static let scopeKey = "linearTicketsScope"

    /// The scope chosen last time, or your own tickets.
    static var savedScope: LinearScope {
        UserDefaults.standard.data(forKey: scopeKey).flatMap { try? JSONDecoder().decode(LinearScope.self, from: $0) } ?? .assigned
    }

    private static let sortKey = "linearTicketsSort"

    /// The order chosen last time, or Linear's own, under statuses.
    static var savedSort: LinearSort {
        UserDefaults.standard.string(forKey: sortKey).flatMap(LinearSort.init(rawValue:)) ?? .status
    }

    init(scope: LinearScope = PickUpTicketsModel.savedScope, sort: LinearSort = PickUpTicketsModel.savedSort) {
        self.scope = scope
        self.sort = sort
    }

    /// The scopes on offer: yours, nobody's, then each team you're on.
    /// The one showing stays in the list even if its team has gone.
    var scopes: [LinearScope] {
        let all = [.assigned, .unassigned] + teams.map(\.scope)
        return all.contains(scope) ? all : all + [scope]
    }

    /// Shows another scope's tickets, and unticks the ones from the last.
    func setScope(_ new: LinearScope, store: AppStore) {
        guard new != scope, step == .choose else { return }
        scope = new
        if let data = try? JSONEncoder().encode(new) { UserDefaults.standard.set(data, forKey: Self.scopeKey) }
        issues = []
        chosen = []
        hasMore = false
        loadProblem = nil
        Task { await load(from: store) }
    }

    /// Orders the list another way. A list too long to hold everything
    /// asks Linear again, since the newest tickets and the ones changed
    /// last aren't the same ones.
    func setSort(_ new: LinearSort, store: AppStore) {
        guard new != sort, step == .choose else { return }
        sort = new
        UserDefaults.standard.set(new.rawValue, forKey: Self.sortKey)
        if hasMore { Task { await load(from: store) } }
    }

    /// What the filter leaves, in the order chosen.
    var shown: [LinearIssue] {
        let matching = issues.filter { $0.matches(search) }
        return sort == .newest ? LinearIssue.newestFirst(matching) : matching
    }

    /// What's shown, under its statuses in Linear's order.
    var groups: [LinearIssueGroup] { LinearIssue.grouped(shown) }

    /// True while the cards are up, to check or while agents start.
    var isReviewing: Bool { step == .review || step == .starting }

    /// The ticked tickets, in the list's order.
    var chosenIssues: [LinearIssue] { issues.filter { chosen.contains($0.identifier) && running[$0.identifier] == nil } }

    /// What blocks each ticket from starting, by identifier.
    var problems: [String: String] {
        LinearPickup.problems(tickets, existing: existing,
                              names: Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0.name) }))
    }

    /// Also waits for branch names to load, so a clash can't slip through.
    var canStart: Bool { !tickets.isEmpty && problems.isEmpty && loading.isEmpty }

    func load(from store: AppStore) async {
        projects = TaskSplitter.projects(in: store)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        repos = TaskSplitter.repos(in: store)
        isConnected = LinearAccount.shared.isConnected
        guard isConnected else {
            isLoading = false
            return
        }
        loadGeneration += 1
        let current = loadGeneration
        isLoading = true
        if issues.isEmpty { show(LinearIssues.cached(scope, sort: sort), store: store) }
        if teams.isEmpty { teams = LinearIssues.cachedTeams }
        // The teams fill the menu, and say where to look for tickets
        // nobody has. The list is still worth showing without them.
        if scope == .unassigned {
            if case .success(let found) = await LinearIssues.teams() { teams = found }
            guard current == loadGeneration else { return }
        } else {
            Task { if case .success(let found) = await LinearIssues.teams() { teams = found } }
        }
        let result = await LinearIssues.load(scope, teams: teams, sort: sort)
        guard current == loadGeneration else { return }
        switch result {
        case .success(let loaded):
            show(loaded, store: store)
            loadProblem = nil
        case .failure(let failure): loadProblem = failure.message
        }
        isLoading = false
    }

    /// Looks again at which tickets have an agent, after one starts or
    /// its worktree goes away.
    func refreshRunning(store: AppStore) { show(LinearIssues.Scoped(issues: issues, hasMore: hasMore), store: store) }

    func clearChosen() { chosen = [] }

    private func show(_ loaded: LinearIssues.Scoped, store: AppStore) {
        issues = loaded.issues
        hasMore = loaded.hasMore
        running = TicketPickup.running(loaded.issues, in: store)
        chosen = chosen.filter { id in loaded.issues.contains { $0.identifier == id } && running[id] == nil }
    }

    func toggle(_ issue: LinearIssue) {
        guard running[issue.identifier] == nil else { return }
        if !chosen.insert(issue.identifier).inserted { chosen.remove(issue.identifier) }
    }

    /// Works out each ticked ticket's project, then shows the cards.
    func match(store: AppStore) {
        let picked = chosenIssues
        guard !picked.isEmpty, step == .choose else { return }
        generation += 1
        let current = generation
        step = .matching
        error = nil
        Task {
            let cards = await TicketPickup.match(picked, store: store)
            guard current == generation else { return }
            tickets = cards
            startErrors = [:]
            existing = [:]
            step = .review
            for id in Set(cards.compactMap(\.projectID)) { loadBranches(id) }
        }
    }

    /// Back to the list, ticks intact.
    func chooseAgain() {
        generation += 1
        step = .choose
    }

    func remove(_ id: String) {
        tickets.removeAll { $0.id == id }
        chosen.remove(id)
        startErrors[id] = nil
        if tickets.isEmpty { step = .choose }
    }

    func setProject(_ projectID: UUID?, for id: String) {
        guard let index = tickets.firstIndex(where: { $0.id == id }) else { return }
        tickets[index].projectID = projectID
        tickets[index].unsure = nil
        if let projectID, existing[projectID] == nil { loadBranches(projectID) }
    }

    /// Drops a match still in flight. The page calls this when it closes.
    func cancel() { generation += 1 }

    /// Starts every ticket. Ones that fail stay, with their errors. True
    /// when all of them started.
    func start(store: AppStore, terminals: TerminalManager) async -> Bool {
        guard canStart, step == .review else { return false }
        step = .starting
        startErrors = [:]
        error = nil
        let failures = await TicketPickup.start(tickets, anyones: scope != .assigned, store: store, terminals: terminals)
        Analytics.capture(.agentStarted, ["kind": "linear_pickup", "count": tickets.count - failures.count, "from_phone": false, "from_linear": true])
        tickets.removeAll { failures[$0.id] == nil }
        startErrors = failures
        // The ones that started now show their agents in the list.
        refreshRunning(store: store)
        guard !failures.isEmpty else {
            step = .choose
            return true
        }
        // A failed start can leave a branch behind; read them again.
        for id in Set(tickets.compactMap(\.projectID)) { loadBranches(id) }
        step = .review
        return false
    }

    private func loadBranches(_ projectID: UUID) {
        guard let repo = repos[projectID], !loading.contains(projectID) else { return }
        loading.insert(projectID)
        Task {
            let branches = await TaskSplitter.existingBranches(repo: repo)
            existing[projectID] = branches
            loading.remove(projectID)
        }
    }
}
