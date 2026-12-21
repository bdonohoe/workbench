import BenchKit
import Foundation

/// A repo's open issues, asked of its host (`CodeHost`) the same way pull
/// requests are: a repo that isn't on a host, or a Mac without the host's
/// tool, simply has none.
enum GitHubIssues {
    /// The last answer for each repo, so the New Agent sheet can offer
    /// issues the moment it opens while a fresh list loads.
    @MainActor private static var cache: [URL: [GitHubIssue]] = [:]

    @MainActor static func cached(repo: URL) -> [GitHubIssue] {
        cache[repo.standardizedFileURL] ?? []
    }

    /// The repo's open issues, newest first. Empty when there are none or
    /// GitHub couldn't be asked; a failure keeps the last list.
    @MainActor static func load(repo: URL) async -> [GitHubIssue] {
        let key = repo.standardizedFileURL
        guard case .success(let issues) = await CodeHosts.ask(repo, { $0.openIssues(limit: 200, in: repo) }) else {
            return cache[key] ?? []
        }
        cache[key] = issues
        return issues
    }

    /// One issue by number, open or not, for `bench agent --issue`.
    /// Nil when the host's tool isn't installed or couldn't say (no
    /// remote on the host, no login, no such issue).
    static func issue(_ number: Int, repo: URL) async -> GitHubIssue? {
        try? await CodeHosts.ask(repo) { $0.issue(number, in: repo) }.get()
    }
}
