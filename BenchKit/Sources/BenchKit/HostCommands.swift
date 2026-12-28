import Foundation

/// How an agent reaches a repo's host from a shell, for the prompts
/// Workbench writes: `gh` for GitHub, `fj` for Forgejo.
public enum HostCommands: Hashable, Sendable {
    case github
    /// Forgejo through `fj` (https://rasterhub.com/rasterstate/fj), which
    /// finds the server and repo from the folder it runs in. `headOwner`
    /// is set when this checkout's branches are on a fork, so pull
    /// requests are opened from it.
    case forgejo(server: String, repo: String, headOwner: String? = nil)

    /// The host's name: "GitHub".
    public var name: String {
        switch self {
        case .github: "GitHub"
        case .forgejo: "Forgejo"
        }
    }

    /// A command: "gh pr view 12".
    public func command(_ arguments: String) -> String {
        switch self {
        case .github: "gh \(arguments)"
        case .forgejo: "fj \(arguments)"
        }
    }

    public func issueView(_ number: Int) -> String { command("issue view \(number) --comments") }
    public func pullRequestView(_ number: Int) -> String { command("pr view \(number) --comments") }
    public func pullRequestDiff(_ number: Int) -> String { command("pr diff \(number)") }
    public func pullRequestChecks(_ number: Int) -> String { command("pr checks \(number)") }
    public var failedRunLog: String { command("run view <run id> --log-failed") }

    /// Where the comments left on a pull request's lines are read.
    public func lineComments(_ number: Int) -> String {
        switch self {
        case .github:
            "`gh api repos/{owner}/{repo}/pulls/\(number)/comments`"
        case .forgejo(_, let repo, _):
            "`fj api /repos/\(repo)/pulls/\(number)/reviews` and each review's `/comments`"
        }
    }

    /// What an agent working in the repo is told from the start, so the
    /// prompts that name GitHub's tools (Open PR and Merge, which you can
    /// reword) still get done the right way. Nil on GitHub, where agents
    /// reach for `gh` anyway.
    public var note: String? {
        switch self {
        case .github:
            return nil
        case .forgejo(let server, let repo, let headOwner):
            let fork = headOwner.map { " Pull requests from this checkout's branches are opened from the fork, with `-H \($0):<branch>`." } ?? ""
            return """
            This repo is on Forgejo (\(server), \(repo)), not GitHub. Reach it with fj, not gh or tea: its commands \
            mostly mirror gh's (fj pr create, fj pr view, fj pr checks, fj pr merge, fj issue view, \
            fj run view <run id> --log-failed, fj api). Where a request names gh, do the same with fj.\(fork)
            """
        }
    }
}
