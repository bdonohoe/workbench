import BenchKit
import Foundation

/// Picks up your Linear tickets: lists them, works out which project each
/// belongs to, and starts an agent for each one you choose. The Pick Up
/// Tickets sheet and the iPhone both go through here.
@MainActor
enum TicketPickup {
    // MARK: Remembered projects

    private static var mappingsFile: URL { BenchPaths.support.appendingPathComponent("linear-projects.json") }

    /// Which project tickets from each Linear team or project went to
    /// last time, so the next one lands there without asking.
    static func mappings(file: URL? = nil) -> [String: UUID] {
        guard let data = try? Data(contentsOf: file ?? mappingsFile) else { return [:] }
        return (try? JSONDecoder().decode([String: UUID].self, from: data)) ?? [:]
    }

    static func remember(_ issue: LinearIssue, projectID: UUID, file: URL? = nil) {
        let file = file ?? mappingsFile
        var all = mappings(file: file)
        LinearPickup.remember(issue, projectID: projectID, in: &all)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(all).write(to: file, options: .atomic)
    }

    // MARK: Listing

    /// The agents already working on tickets, by ticket identifier.
    static func running(_ issues: [LinearIssue], in store: AppStore) -> [String: UUID] {
        let worktrees = store.projects.filter(\.isWorktree)
            .map { LinearPickup.Worktree(id: $0.id, branch: $0.branch, ticket: $0.linear?.identifier) }
        var result: [String: UUID] = [:]
        for issue in issues {
            if let id = LinearPickup.running(issue, in: worktrees) { result[issue.identifier] = id }
        }
        return result
    }

    // MARK: Matching

    /// The tickets as cards, each with its project: the one remembered
    /// for its team or Linear project, else Claude's guess. Claude is only
    /// asked when something isn't remembered, and if it can't be asked the
    /// cards simply ask you.
    static func match(_ issues: [LinearIssue], store: AppStore) async -> [PickupTicket] {
        let projects = TaskSplitter.projects(in: store)
        let mappings = mappings()
        let asking = LinearPickup.unmatched(issues, mappings: mappings, projects: projects)
        var guesses: [String: LinearPickup.Guess] = [:]
        if !asking.isEmpty {
            let profile = store.selectedProjectID.map { ClaudeAccounts.shared.profile(store.claudeAccountID(for: $0)) } ?? .main()
            guesses = await guess(asking, projects: projects, profile: profile)
        }
        return LinearPickup.cards(for: issues, mappings: mappings, guesses: guesses, projects: projects)
    }

    private nonisolated static func guess(_ issues: [LinearIssue], projects: [SplitProject], profile: ClaudeProfile) async -> [String: LinearPickup.Guess] {
        let reply = await Task.detached(priority: .userInitiated) {
            AgentRunner.ask(LinearPickup.input(issues: issues, projects: projects),
                            instructions: LinearPickup.instructions, timeout: 60, profile: profile)
        }.value
        return reply.flatMap { try? LinearPickup.parse($0, projects: projects) } ?? [:]
    }

    // MARK: Brain Dump

    /// Ties Brain Dump tasks that name one of your tickets to it. With
    /// Linear not connected, or not answering, the tasks come back as
    /// they were.
    static func attachTickets(to tasks: [DraftTask], projects: Set<UUID>) async -> [DraftTask] {
        guard LinearAccount.shared.isConnected, !tasks.isEmpty else { return tasks }
        var issues = LinearIssues.cached
        if issues.isEmpty, case .success(let loaded) = await LinearIssues.load() { issues = loaded }
        return LinearPickup.attaching(issues, to: tasks, mappings: mappings(), projects: projects)
    }

    // MARK: Starting

    /// Starts an agent for each ticket, one at a time, without moving the
    /// selection. Returns why each failure failed, by ticket identifier;
    /// empty when everything started. Each ticket that starts teaches
    /// Workbench where tickets like it go.
    static func start(_ tickets: [PickupTicket], store: AppStore, terminals: TerminalManager) async -> [String: String] {
        var failures: [String: String] = [:]
        for ticket in tickets {
            guard let projectID = ticket.projectID, let parent = store.project(projectID) else {
                failures[ticket.id] = "This project is no longer in Workbench."
                continue
            }
            do {
                let prepared = try await LinearAgent.prepare(ticket.issue.identifier)
                try await LinearAgent.start(prepared, parent: parent, branch: ticket.branch.trimmingCharacters(in: .whitespaces),
                                            base: await AgentLauncher.preferredBase(repo: parent.url),
                                            prompt: LinearTask.prompt(for: prepared.issue, adding: ticket.more),
                                            select: false, store: store, terminals: terminals)
                remember(ticket.issue, projectID: projectID)
            } catch {
                failures[ticket.id] = error.localizedDescription
            }
        }
        return failures
    }
}
