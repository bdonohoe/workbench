import BenchKit
import Foundation

/// A service that hosts repos, and how Workbench reads it: the pull
/// request for a branch and its checks, a repo's open issues and pull
/// requests, and the deploys that follow a merge. GitHub's (`GitHubHost`)
/// is the only one so far.
///
/// Each call blocks while the host answers, so make it off the main
/// thread. The issues and pull requests are `GitHubIssue` and
/// `GitHubPullRequest`, named for the host they were first read from.
nonisolated protocol CodeHost: Sendable {
    /// The host's name, for messages: "GitHub".
    var name: String { get }
    /// Whether the tool Workbench asks the host through is installed.
    var isInstalled: Bool { get }

    /// The host for a folder whose repo is on it, going by its remotes,
    /// or nil. Hosts other than GitHub claim the folders that are theirs;
    /// one no other host claims is GitHub's (`CodeHosts.host(for:)`).
    static func claim(_ remotes: [GitRemote], in root: URL) async -> Self?

    /// The pull request for a branch, open or not, and its checks. Nil
    /// when there's none, or the host couldn't be asked. `base` is the
    /// branch it would merge into, like "main", when that's known.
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
}

/// Which host each folder's repo is on, decided from its git remotes the
/// first time it's asked and kept. A folder no other host claims is
/// GitHub's, as every folder always was: the GitHub CLI then says for
/// itself whether the repo is on GitHub.
nonisolated enum CodeHosts {
    /// The hosts that may claim a folder before GitHub, in the order asked.
    static let others: [any CodeHost.Type] = [ForgejoHost.self]
    static let github = GitHubHost()

    private static let known = Known()

    /// The host for a folder: a repo's own checkout or one of its worktrees.
    static func host(for root: URL) async -> any CodeHost {
        guard !others.isEmpty else { return github }
        let key = root.standardizedFileURL
        if let host = await known.host(for: key) { return host }
        let listing = await GitClient(root: root).optionalString(["remote", "-v"]) ?? ""
        let remotes = GitRemote.all(in: listing)
        var found: any CodeHost = github
        for other in others {
            if let host = await other.claim(remotes, in: root) {
                found = host
                break
            }
        }
        await known.set(found, for: key)
        return found
    }

    /// Runs a blocking call to a folder's host off the main thread.
    static func ask<T: Sendable>(_ root: URL, _ call: @escaping @Sendable (any CodeHost) -> T) async -> T {
        let host = await host(for: root)
        return await Task.detached(priority: .userInitiated) { call(host) }.value
    }

    private actor Known {
        var hosts: [URL: any CodeHost] = [:]
        func host(for root: URL) -> (any CodeHost)? { hosts[root] }
        func set(_ host: any CodeHost, for root: URL) { hosts[root] = host }
    }
}
