import BenchKit
import Foundation
import os

/// A service that hosts repos, and how Workbench reads it: the pull
/// request for a branch and its checks, a repo's open issues and pull
/// requests, and the deploys that follow a merge. GitHub's (`GitHubHost`)
/// and Forgejo's (`ForgejoHost`).
///
/// Each call blocks while the host answers, so make it off the main
/// thread. The issues and pull requests are `GitHubIssue` and
/// `GitHubPullRequest`, named for the host they were first read from.
nonisolated protocol CodeHost: Sendable {
    /// The host's name, for messages: "GitHub".
    var name: String { get }
    /// Whether the tool Workbench asks the host through is installed.
    var isInstalled: Bool { get }
    /// The commands an agent reaches this repo's host with, for prompts.
    var commands: HostCommands { get }
    /// Variables for a terminal tab in this repo, so the host's tool
    /// finds it when an agent runs it without flags of its own.
    var environment: [String: String] { get }
    /// The tool Workbench asks the host through: "the GitHub CLI".
    var toolName: String { get }
    /// What to do when the host's tool is missing or signed out: "Install
    /// it with `brew install gh`, then `gh auth login`."
    var setUpHint: String { get }

    /// The host for a folder whose repo is on it, going by its remotes,
    /// or nil. Hosts other than GitHub claim the folders that are theirs;
    /// one no other host claims is GitHub's (`CodeHosts.host(for:)`).
    static func claim(_ remotes: [GitRemote], in root: URL) async -> Self?

    /// The pull request for a branch, open or not, and its checks. Nil
    /// when there's none, or the host couldn't be asked. `base` is what
    /// the branch is compared with, like "origin/main", when that's known.
    /// The pull request may still be into another.
    func pullRequest(forBranch branch: String, base: String?, in root: URL) -> PullRequestInfo?
    /// One pull request by number, open or not.
    func pullRequest(_ number: Int, in root: URL) -> Result<GitHubPullRequest, GitHubProblem>
    /// The repo's open pull requests, most recently changed first.
    func openPullRequests(limit: Int, in root: URL) -> Result<[GitHubPullRequest], GitHubProblem>
    /// The repo's open issues, newest first.
    func openIssues(limit: Int, in root: URL) -> Result<[GitHubIssue], GitHubProblem>
    /// One issue by number, open or not.
    func issue(_ number: Int, in root: URL) -> Result<GitHubIssue, GitHubProblem>
    /// What an issue asks for, as it reads now.
    func issueText(_ number: Int, in root: URL) -> (title: String, body: String)?
    /// Checks out a pull request's branch as `branch` in `folder`, a
    /// worktree of the repo with nothing checked out yet.
    func checkOut(pullRequest number: Int, as branch: String, in folder: URL) -> Result<Void, GitHubProblem>
    /// Where the deploys of a merged commit stand. A host without deploys
    /// says the repo never deploys, so nothing waits for one.
    func deployments(of sha: String, repo: String) -> Deployments.LoadResult
}

nonisolated extension CodeHost {
    /// A host that's only the one left when no other claims a folder
    /// never claims one itself.
    static func claim(_ remotes: [GitRemote], in root: URL) async -> Self? { nil }

    func deployments(of sha: String, repo: String) -> Deployments.LoadResult { .repoNeverDeploys }

    var environment: [String: String] { [:] }
}

/// Which host each folder's repo is on, decided from its git remotes the
/// first time it's asked and kept. A folder no other host claims is
/// GitHub's, as every folder always was: the GitHub CLI then says for
/// itself whether the repo is on GitHub. That's asked again after a
/// minute, so a host's tool installed or signed in to since takes over.
nonisolated enum CodeHosts {
    /// The hosts that may claim a folder before GitHub, in the order asked.
    static let others: [any CodeHost.Type] = [ForgejoHost.self]
    static let github = GitHubHost()

    private struct Answers {
        /// Goes up at `forget()`. An answer from an earlier round is still
        /// used by code that can't wait, until the new one is in.
        var round = 0
        var hosts: [String: (host: any CodeHost, at: Date, round: Int)] = [:]

        /// A folder's host, unless it's due to be asked about again.
        func current(_ key: String) -> (any CodeHost)? {
            guard let entry = hosts[key], entry.round == round,
                  !(entry.host is GitHubHost) || Date().timeIntervalSince(entry.at) < 60 else { return nil }
            return entry.host
        }
    }
    private static let answers = OSAllocatedUnfairLock(initialState: Answers())

    /// The host for a folder: a repo's own checkout or one of its worktrees.
    static func host(for root: URL) async -> any CodeHost {
        guard !others.isEmpty else { return github }
        let key = root.standardizedFileURL.path
        let (current, round) = answers.withLock { ($0.current(key), $0.round) }
        if let current { return current }
        let listing = await GitClient(root: root).optionalString(["remote", "-v"]) ?? ""
        let remotes = GitRemote.all(in: listing)
        var found: any CodeHost = github
        for other in others {
            if let host = await other.claim(remotes, in: root) {
                found = host
                break
            }
        }
        let host = found
        answers.withLock { answers in
            // An older round's answer doesn't replace a newer one's.
            if let there = answers.hosts[key], there.round > round { return }
            answers.hosts[key] = (host, Date(), round)
        }
        return host
    }

    /// Whether a folder's host is known and not due to be asked about
    /// again, so a tab opened there now gets the right one.
    static func isSettled(_ root: URL) -> Bool {
        guard !others.isEmpty else { return true }
        return answers.withLock { $0.current(root.standardizedFileURL.path) != nil }
    }

    /// Works a folder's host out before a tab opens there, since the tab
    /// takes the host's environment and its agent is told about the host
    /// only at the start. Gives up waiting after `limit`, so a server that
    /// doesn't answer can't keep a terminal from opening.
    static func settle(_ root: URL, within limit: Duration = .seconds(3)) async {
        guard !isSettled(root) else { return }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let waiting = OSAllocatedUnfairLock(initialState: true)
            let finish: @Sendable () -> Void = {
                let first = waiting.withLock { waiting in
                    defer { waiting = false }
                    return waiting
                }
                if first { done.resume() }
            }
            Task.detached {
                _ = await host(for: root)
                finish()
            }
            Task.detached {
                try? await Task.sleep(for: limit)
                finish()
            }
        }
    }

    /// Works every folder's host out again, and asks the hosts' tools
    /// again who's signed in: after a sign-in, or from Try Again. Until
    /// then `known` still gives the last answer.
    static func forget() async {
        ForgejoCLI.forget()
        await ForgejoServers.shared.forget()
        // Last, so nothing worked out from the old logins counts as new.
        answers.withLock { $0.round += 1 }
    }

    /// The host for a folder, if it's been worked out already: for code
    /// that can't wait, like a prompt sent from a button. Workbench asks
    /// before it opens a tab in a folder and as it reads its pull request,
    /// so by the time there's a button to press it's known.
    static func known(_ root: URL) -> (any CodeHost)? {
        guard !others.isEmpty else { return github }
        return answers.withLock { $0.hosts[root.standardizedFileURL.path]?.host }
    }

    /// The name of a folder's host, for words like "Open on GitHub".
    static func name(for root: URL) -> String {
        known(root)?.name ?? github.name
    }

    /// The commands for a folder's host, or GitHub's while it isn't known.
    static func commands(for root: URL) -> HostCommands {
        known(root)?.commands ?? .github
    }

    /// Runs a blocking call to a folder's host off the main thread.
    static func ask<T: Sendable>(_ root: URL, _ call: @escaping @Sendable (any CodeHost) -> T) async -> T {
        let host = await host(for: root)
        return await Task.detached(priority: .userInitiated) { call(host) }.value
    }
}
