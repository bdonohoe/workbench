import BenchKit
import Foundation

/// GitHub, read through the GitHub CLI (`gh`), which finds the repo from
/// the folder's remotes and uses its own login.
nonisolated struct GitHubHost: CodeHost {
    var name: String { "GitHub" }
    var isInstalled: Bool { GitHubCLI.path != nil }
    var commands: HostCommands { .github }
    var toolName: String { "the GitHub CLI" }
    var setUpHint: String { "Install it with `brew install gh`, then `gh auth login`." }

    func pullRequest(forBranch branch: String, base: String?, in root: URL) -> PullRequestInfo? {
        // Fails when there's no PR, no GitHub remote, or no login.
        let fields = "number,title,url,state,isDraft,statusCheckRollup,baseRefName,headRefOid,mergeCommit,mergedAt"
        guard let data = try? GitHubCLI.run(["pr", "view", branch, "--json", fields], in: root).get() else { return nil }
        return PullRequests.parse(data)
    }

    func pullRequest(_ number: Int, in root: URL) -> Result<GitHubPullRequest, GitHubProblem> {
        GitHubCLI.run(["pr", "view", "\(number)", "--json", GitHubPullRequest.jsonFields], in: root).flatMap { data in
            GitHubPullRequest.parseOne(data).map { .success($0) } ?? .failure(.other("GitHub has no pull request #\(number) here."))
        }
    }

    func openPullRequests(limit: Int, in root: URL) -> Result<[GitHubPullRequest], GitHubProblem> {
        GitHubCLI.run(["pr", "list", "--state", "open", "--limit", "\(limit)", "--json", GitHubPullRequest.jsonFields], in: root)
            .map(GitHubPullRequest.parseList)
    }

    func openIssues(limit: Int, in root: URL) -> Result<[GitHubIssue], GitHubProblem> {
        GitHubCLI.run(["issue", "list", "--state", "open", "--limit", "\(limit)", "--json", GitHubIssue.jsonFields], in: root)
            .map(GitHubIssue.parseList)
    }

    func issue(_ number: Int, in root: URL) -> Result<GitHubIssue, GitHubProblem> {
        GitHubCLI.run(["issue", "view", "\(number)", "--json", GitHubIssue.jsonFields], in: root).flatMap { data in
            GitHubIssue.parseOne(data).map { .success($0) } ?? .failure(.other("GitHub has no issue #\(number) here."))
        }
    }

    func issueText(_ number: Int, in root: URL) -> (title: String, body: String)? {
        struct Issue: Decodable {
            var title: String
            var body: String?
        }
        guard let data = try? GitHubCLI.run(["issue", "view", "\(number)", "--json", "title,body"], in: root).get(),
              let issue = try? JSONDecoder().decode(Issue.self, from: data) else { return nil }
        return (issue.title, issue.body ?? "")
    }

    func checkOut(pullRequest number: Int, as branch: String, in folder: URL) -> Result<Void, GitHubProblem> {
        GitHubCLI.run(["pr", "checkout", "\(number)", "--branch", branch], in: folder).map { _ in () }
    }

    /// From the GitHub Deployments that hosting services (Railway,
    /// Vercel, Netlify, Render, and others) post for each commit.
    func deployments(of sha: String, repo: String) -> Deployments.LoadResult {
        Deployments.load(repo: repo, sha: sha) { path in
            guard let data = try? GitHubCLI.run(["api", path], in: nil).get() else { return nil }
            return try? JSONSerialization.jsonObject(with: data)
        }
    }
}
