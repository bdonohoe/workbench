import BenchKit
import Foundation
import os

/// Forgejo, read through its CLI, `fj` (https://rasterhub.com/rasterstate/fj),
/// which keeps the login for each server. A folder is Forgejo's when one
/// of its remotes is on a server `fj` is signed in to.
///
/// Workbench reads Forgejo's own REST API through `fj api`, so what comes
/// back is the server's JSON as documented, whatever `fj` makes of it in
/// its other commands.
nonisolated struct ForgejoHost: CodeHost {
    /// The server, as `fj` knows it: "git.example.org".
    var server: String
    /// The repo pull requests and issues are on, "owner/name": the one
    /// `upstream` names when it's on the same server, so a fork's pull
    /// requests are found where they're opened.
    var repo: String
    /// Whose branches this folder's are: the owner of the repo `origin`
    /// names, which is a fork's owner in a fork's clone.
    var headOwner: String
    /// The remote `repo` was read from, which a pull request's branch is
    /// fetched from.
    var remote: String

    var name: String { "Forgejo" }
    var isInstalled: Bool { ForgejoCLI.path != nil }
    var commands: HostCommands {
        .forgejo(server: server, repo: repo, headOwner: repo.hasPrefix(headOwner + "/") ? nil : headOwner)
    }
    /// `fj` reads the server from FJ_HOST, with the repo it was pinned to
    /// when the remote doesn't say (`pin`).
    var environment: [String: String] { ["FJ_HOST": server] }
    var toolName: String { "fj, the Forgejo CLI" }
    var setUpHint: String { "Sign in to \(server) with `fj auth login --host \(server)`, using a token that can write to repositories and issues." }

    static func claim(_ remotes: [GitRemote], in root: URL) async -> ForgejoHost? {
        guard ForgejoCLI.path != nil else { return nil }
        let servers = await ForgejoServers.shared.signedIn()
        guard !servers.isEmpty else { return nil }
        var found: [(remote: GitRemote, server: String)] = []
        for remote in remotes where !isGitHub(remote) {
            if let server = await ForgejoServers.shared.server(for: remote, among: servers) {
                found.append((remote, server))
            }
        }
        guard let base = base(of: remotes, on: found) else { return nil }
        let origin = found.first { $0.remote.name == "origin" && $0.server == base.server }
        if base.remote.host != base.server || base.remote.port != nil {
            await pin(base.remote.slug, server: base.server, in: root)
        }
        return ForgejoHost(server: base.server, repo: base.remote.slug,
                           headOwner: (origin ?? base).remote.owner, remote: base.remote.name)
    }

    /// The remote pull requests and issues are read from, given the ones on
    /// a Forgejo server, or nil when the folder isn't Forgejo's. `origin`,
    /// where branches are pushed, says whose it is: a GitHub repo with a
    /// mirror on Forgejo is still GitHub's. Without an `origin`, the first
    /// remote on either does.
    static func base(of remotes: [GitRemote],
                     on forgejo: [(remote: GitRemote, server: String)]) -> (remote: GitRemote, server: String)? {
        let ordered = ordered(remotes)
        func server(of remote: GitRemote) -> String? { forgejo.first { $0.remote == remote }?.server }
        guard let decider = ordered.first(where: { $0.name == "origin" })
                ?? ordered.first(where: { isGitHub($0) || server(of: $0) != nil }),
              let server = server(of: decider) else { return nil }
        // `upstream` on the same server comes before a fork's `origin`.
        return ordered.lazy.compactMap { remote in forgejo.first { $0.remote == remote && $0.server == server } }.first
    }

    private static func isGitHub(_ remote: GitRemote) -> Bool {
        remote.host == "github.com" || remote.host == "ssh.github.com"
    }

    /// `fj` takes the server from the remote's address, so it can't find a
    /// repo whose remote is on another host or port, like SSH on its own
    /// port. Pinning the repo (`fj repo set-default`, which the repo's
    /// worktrees share) and FJ_HOST in its tabs (`environment`) lets a
    /// plain `fj pr create` work there. A repo pinned already is left alone.
    private static func pin(_ repo: String, server: String, in root: URL) async {
        guard await GitClient(root: root).optionalString(["config", "--get", "fj.resolved"]) == nil else { return }
        _ = await Task.detached { ForgejoCLI.run(["repo", "set-default", repo, "--host", server], in: root) }.value
    }

    /// `upstream`, then `origin`, then the rest, the order `fj` itself
    /// looks for a repo in.
    static func ordered(_ remotes: [GitRemote]) -> [GitRemote] {
        let rank = ["upstream": 0, "origin": 1]
        return remotes.enumerated()
            .sorted { (rank[$0.element.name] ?? 2, $0.offset) < (rank[$1.element.name] ?? 2, $1.offset) }
            .map(\.element)
    }

    // MARK: Pull requests

    func pullRequest(forBranch branch: String, base: String?, in root: URL) -> PullRequestInfo? {
        let found = Self.find(branch: branch, owner: headOwner, base: base, in: repo) { path in
            guard case .success(let json) = api(path) else { return nil }
            return json
        }
        guard let found, var info = Self.pullRequestInfo(found) else { return nil }
        guard let commit = info.headCommit else { return info }
        if let checks = checks(of: commit) {
            info.checks = checks.state
            info.passedCount = checks.passed
            info.totalCount = checks.total
            info.failingNames = checks.failing
        } else {
            info.checksUnread = true
        }
        return info
    }

    /// The pull request for `owner`'s `branch`, whatever it merges into.
    /// `ask` reads an API path, or gives nil when it couldn't.
    static func find(branch: String, owner: String, base: String?, in repo: String, ask: (String) -> Any?) -> [String: Any]? {
        guard let answer = ask("repos/\(repo)/pulls?state=all&sort=recentupdate&limit=50&head=\(escaped(branch))") else { return nil }
        let recent = entries(in: answer)
        if let pull = pick(from: recent, branch: branch, owner: owner, base: base) { return pull }
        // An older Forgejo ignores `head` and gives every branch's, so one
        // that's changed since may be further back. Those can still find it
        // by its base and head together.
        if let base, recent.contains(where: { ($0["head"] as? [String: Any]).flatMap(headBranch) != branch }) {
            for name in baseNames(base) {
                if let pull = ask("repos/\(repo)/pulls/\(escaped(name))/\(escaped(owner)):\(escaped(branch))") as? [String: Any] { return pull }
            }
        }
        // One from a fork is checked out as "pr-12" (`GitHubPullRequest.branch`),
        // which is also what `fj pr checkout` calls any of them.
        if branch.hasPrefix("pr-"), let number = Int(branch.dropFirst(3)), number > 0 {
            return ask("repos/\(repo)/pulls/\(number)") as? [String: Any]
        }
        return nil
    }

    /// A branch's pull request among several, since a branch can be used
    /// again: an open one, into `base` if there are several, or else the
    /// newest.
    static func pick(from pulls: [[String: Any]], branch: String, owner: String, base: String?) -> [String: Any]? {
        let bases = base.map(baseNames) ?? []
        func rank(_ pull: [String: Any]) -> (Int, Int, Int) {
            let into = (pull["base"] as? [String: Any])?["ref"] as? String
            let isOpen = pull["state"] as? String == "open"
            return (isOpen ? 1 : 0, isOpen && into.map(bases.contains) == true ? 1 : 0, pull["number"] as? Int ?? 0)
        }
        return pulls.filter { isHead(of: $0, branch: branch, owner: owner) }.max { rank($0) < rank($1) }
    }

    /// The branch a ref like "origin/release/1.0" may name on the server:
    /// without its remote, or as it is when it's a local branch.
    static func baseNames(_ ref: String) -> [String] {
        let parts = ref.split(separator: "/", maxSplits: 1)
        return parts.count == 2 ? [String(parts[1]), ref] : [ref]
    }

    /// What's in a list of pull requests or issues. Forgejo puts a null
    /// where it couldn't read one.
    static func entries(in json: Any) -> [[String: Any]] {
        (json as? [Any] ?? []).compactMap { $0 as? [String: Any] }
    }

    /// A name for one part of an API address, where a branch's "#", "%" or
    /// "/" would mean something else.
    static func escaped(_ name: String) -> String {
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return name.addingPercentEncoding(withAllowedCharacters: plain) ?? name
    }

    func pullRequest(_ number: Int, in root: URL) -> Result<GitHubPullRequest, GitHubProblem> {
        api("repos/\(repo)/pulls/\(number)").flatMap { json in
            guard let dict = json as? [String: Any], var pull = Self.pullRequest(dict) else {
                return .failure(.other("Forgejo has no pull request #\(number) here."))
            }
            if let checks = ((dict["head"] as? [String: Any])?["sha"] as? String).flatMap(checks(of:)) {
                switch checks.state {
                case .none: pull.checks = .none
                case .pending: pull.checks = .pending
                case .passing: pull.checks = .passing
                case .failing: pull.checks = .failing
                }
                pull.failingChecks = checks.failing
            }
            return .success(pull)
        }
    }

    func openPullRequests(limit: Int, in root: URL) -> Result<[GitHubPullRequest], GitHubProblem> {
        pages("repos/\(repo)/pulls?state=open&sort=recentupdate", limit: limit).map { $0.compactMap(Self.pullRequest) }
    }

    func checkOut(pullRequest number: Int, as branch: String, in folder: URL) -> Result<Void, GitHubProblem> {
        ForgejoCLI.run(["pr", "checkout", "\(number)", "--branch", branch, "--remote", remote,
                        "--host", server, "-R", repo], in: folder).map { _ in () }
    }

    // MARK: Issues

    func openIssues(limit: Int, in root: URL) -> Result<[GitHubIssue], GitHubProblem> {
        pages("repos/\(repo)/issues?state=open&type=issues", limit: limit).map { $0.compactMap(Self.issue) }
    }

    func issue(_ number: Int, in root: URL) -> Result<GitHubIssue, GitHubProblem> {
        api("repos/\(repo)/issues/\(number)").flatMap { json in
            // Pull requests are issues too, on Forgejo.
            guard let dict = json as? [String: Any], dict["pull_request"] as? [String: Any] == nil,
                  let issue = Self.issue(dict) else {
                return .failure(.other("Forgejo has no issue #\(number) here."))
            }
            return .success(issue)
        }
    }

    func issueText(_ number: Int, in root: URL) -> (title: String, body: String)? {
        guard case .success(let json) = api("repos/\(repo)/issues/\(number)"), let dict = json as? [String: Any],
              let title = dict["title"] as? String else { return nil }
        return (title, dict["body"] as? String ?? "")
    }

    // MARK: Asking

    /// A commit's checks, or nil when Forgejo couldn't say.
    private func checks(of sha: String) -> Checks? {
        Self.allStatuses { page in
            guard case .success(let json) = api("repos/\(repo)/commits/\(sha)/status?limit=50&page=\(page)") else { return nil }
            return json as? [String: Any]
        }.map(Self.checks)
    }

    /// Every status in a commit's combined status, which comes a page at a
    /// time. Its state and total cover only the page they came with, and a
    /// server may give fewer a page than asked for, so only an empty page
    /// is the end. Nil when any page couldn't be read: a check that's
    /// missing could be the one that failed.
    static func allStatuses(_ read: (_ page: Int) -> [String: Any]?) -> [[String: Any]]? {
        var all: [[String: Any]] = []
        for page in 1...100 {
            guard let combined = read(page) else { return nil }
            let statuses = combined["statuses"] as? [[String: Any]] ?? []
            if statuses.isEmpty { return all }
            all += statuses
        }
        return nil
    }

    private func api(_ path: String) -> Result<Any, GitHubProblem> {
        ForgejoCLI.api(path, server: server)
    }

    /// Up to `limit` of a list, a page at a time. Forgejo gives at most 50
    /// a page unless its admin allows more.
    private func pages(_ path: String, limit: Int) -> Result<[[String: Any]], GitHubProblem> {
        var all: [[String: Any]] = []
        var page = 1
        let size = min(limit, 50)
        while all.count < limit {
            switch api("\(path)&limit=\(size)&page=\(page)") {
            case .failure(let problem):
                // A later page that fails still leaves the earlier ones.
                if all.isEmpty { return .failure(problem) }
                return .success(all)
            case .success(let json):
                let items = json as? [Any] ?? []
                all += Self.entries(in: items)
                if items.count < size { return .success(Array(all.prefix(limit))) }
                page += 1
            }
        }
        return .success(Array(all.prefix(limit)))
    }

    // MARK: Reading Forgejo's JSON

    /// Whether a pull request is from `owner`'s `branch`.
    static func isHead(of pull: [String: Any], branch: String, owner: String) -> Bool {
        guard let head = pull["head"] as? [String: Any], headBranch(head) == branch else { return false }
        // A fork that's been deleted leaves no repo to say whose it was.
        guard let login = ((head["repo"] as? [String: Any])?["owner"] as? [String: Any])?["login"] as? String else { return true }
        return login.caseInsensitiveCompare(owner) == .orderedSame
    }

    /// The head's branch. Forgejo names it by its pull request ref
    /// ("refs/pull/12/head") once a fork's branch is gone, but its label
    /// keeps the branch's name.
    static func headBranch(_ head: [String: Any]) -> String? {
        if let ref = head["ref"] as? String, !ref.hasPrefix("refs/") { return ref }
        guard let label = head["label"] as? String else { return nil }
        return label.split(separator: ":", maxSplits: 1).last.map(String.init)
    }

    static func pullRequestInfo(_ json: [String: Any]) -> PullRequestInfo? {
        guard let number = json["number"] as? Int, let url = (json["html_url"] as? String).flatMap(URL.init(string:)) else { return nil }
        let state: PullRequestInfo.State
        if json["merged"] as? Bool == true {
            state = .merged
        } else if json["state"] as? String == "closed" {
            state = .closed
        } else {
            state = json["draft"] as? Bool == true ? .draft : .open
        }
        var info = PullRequestInfo(number: number, title: json["title"] as? String ?? "", url: url, state: state, checks: .none)
        info.base = (json["base"] as? [String: Any])?["ref"] as? String
        info.headCommit = (json["head"] as? [String: Any])?["sha"] as? String
        info.mergeCommit = json["merge_commit_sha"] as? String
        info.mergedAt = date(json["merged_at"])
        return info
    }

    /// A commit's checks, summed up.
    struct Checks: Equatable {
        var state: PullRequestInfo.Checks
        var passed = 0
        var total = 0
        var failing: [String] = []
    }

    /// The checks in the statuses of a commit's combined status
    /// (`commits/{sha}/status`): one per context, its latest.
    static func checks(_ statuses: [[String: Any]]) -> Checks {
        var result = Checks(state: .none)
        var pending = 0
        for status in statuses {
            result.total += 1
            switch status["status"] as? String {
            case "success", "warning", "skipped": result.passed += 1
            case "failure", "error": result.failing.append(status["context"] as? String ?? "check")
            default: pending += 1
            }
        }
        if result.total > 0 {
            result.state = !result.failing.isEmpty ? .failing : pending > 0 ? .pending : .passing
        }
        return result
    }

    static func pullRequest(_ json: [String: Any]) -> GitHubPullRequest? {
        guard let number = json["number"] as? Int, let url = (json["html_url"] as? String).flatMap(URL.init(string:)),
              let head = json["head"] as? [String: Any], let branch = headBranch(head) else { return nil }
        let baseOwner = (((json["base"] as? [String: Any])?["repo"] as? [String: Any])?["owner"] as? [String: Any])?["login"] as? String
        let headOwner = (((head["repo"] as? [String: Any])?["owner"] as? [String: Any])?["login"] as? String)
        var forkOwner: String?
        if let headOwner, let baseOwner, headOwner.caseInsensitiveCompare(baseOwner) != .orderedSame {
            forkOwner = headOwner
        } else if headOwner == nil, (head["ref"] as? String)?.hasPrefix("refs/pull/") == true {
            // Its fork is gone; whoever opened it owned it.
            forkOwner = (json["user"] as? [String: Any])?["login"] as? String ?? "fork"
        }
        let labels = json["labels"] as? [[String: Any]] ?? []
        return GitHubPullRequest(
            number: number, title: json["title"] as? String ?? "", url: url,
            author: (json["user"] as? [String: Any])?["login"] as? String,
            isDraft: json["draft"] as? Bool ?? false, head: branch,
            base: (json["base"] as? [String: Any])?["ref"] as? String, forkOwner: forkOwner,
            labels: labels.compactMap { $0["name"] as? String },
            labelColors: labelColors(labels), updated: date(json["updated_at"]),
            reviewers: (json["requested_reviewers"] as? [[String: Any]] ?? []).compactMap { $0["login"] as? String },
            additions: json["additions"] as? Int, deletions: json["deletions"] as? Int)
    }

    static func issue(_ json: [String: Any]) -> GitHubIssue? {
        guard let number = json["number"] as? Int, let title = json["title"] as? String,
              let url = (json["html_url"] as? String).flatMap(URL.init(string:)) else { return nil }
        let labels = json["labels"] as? [[String: Any]] ?? []
        return GitHubIssue(number: number, title: title, url: url, labels: labels.compactMap { $0["name"] as? String },
                           updated: date(json["updated_at"]),
                           author: (json["user"] as? [String: Any])?["login"] as? String,
                           assignees: (json["assignees"] as? [[String: Any]] ?? []).compactMap { $0["login"] as? String },
                           labelColors: labelColors(labels))
    }

    private static func labelColors(_ labels: [[String: Any]]) -> [String: String] {
        var colors: [String: String] = [:]
        for label in labels {
            guard let name = label["name"] as? String, var color = label["color"] as? String else { continue }
            if color.hasPrefix("#") { color.removeFirst() }
            colors[name] = color
        }
        return colors
    }

    private static func date(_ value: Any?) -> Date? {
        (value as? String).flatMap { try? Date($0, strategy: .iso8601) }
    }
}

/// The Forgejo servers `fj` is signed in to, and which server each remote
/// is on. Kept until `forget()`, except that no login at all, or a remote
/// on none of them, is asked about again after a minute, so signing in or
/// coming back online takes without a relaunch.
actor ForgejoServers {
    static let shared = ForgejoServers()

    /// Whether a server has the repo at a remote's address. Blocks.
    private let hasRepo: @Sendable (_ server: String, _ remote: GitRemote) -> Bool
    private let keepsMisses: TimeInterval

    init(keepsMisses: TimeInterval = 60,
         hasRepo: @escaping @Sendable (String, GitRemote) -> Bool = { ForgejoServers.serves($1, on: $0) }) {
        self.keepsMisses = keepsMisses
        self.hasRepo = hasRepo
    }

    private var accounts: [ForgejoCLI.Account]?
    private var asked = Date.distantPast
    /// By a remote's host and port: the server it's on.
    private var byRemote: [String: String] = [:]
    /// When a repo's address was last found on no server. By repo, not
    /// host: one that's gone says nothing about the others there.
    private var misses: [String: Date] = [:]

    /// The servers `fj` is signed in to.
    func signedIn() async -> [String] {
        await logins().map(\.server)
    }

    /// Who `fj` is signed in as on each server.
    func logins() async -> [ForgejoCLI.Account] {
        if let accounts, !accounts.isEmpty || Date().timeIntervalSince(asked) < 60 { return accounts }
        let listed = await Task.detached(priority: .utility) {
            (try? ForgejoCLI.run(["auth", "list"], in: nil).get()).map { ForgejoCLI.accounts(inAuthList: String(decoding: $0, as: UTF8.self)) } ?? []
        }.value
        accounts = listed
        asked = Date()
        return listed
    }

    /// Who's signed in to one server.
    func login(on server: String) async -> String? {
        await logins().first { $0.server.caseInsensitiveCompare(server) == .orderedSame }?.user
    }

    /// Asks everything again next time, after a sign-in or a new token.
    func forget() {
        accounts = nil
        byRemote = [:]
        misses = [:]
    }

    /// The server a remote is on. Its own host when `fj` knows it. Over
    /// SSH, a server's address can have a host of its own, like
    /// "ssh.example.org:2222" for "example.org": then each server is asked
    /// whether it has the repo at that address.
    func server(for remote: GitRemote, among servers: [String]) async -> String? {
        if let server = servers.first(where: { $0.caseInsensitiveCompare(remote.host) == .orderedSame }) { return server }
        let key = remote.host + (remote.port.map { ":\($0)" } ?? "")
        if let known = byRemote[key] { return known }
        let address = key + "/" + remote.path
        if let missed = misses[address], Date().timeIntervalSince(missed) < keepsMisses { return nil }
        let hasRepo = hasRepo
        let found = await Task.detached(priority: .utility) { servers.first { hasRepo($0, remote) } }.value
        if let found { byRemote[key] = found } else { misses[address] = Date() }
        return found
    }

    private static func serves(_ remote: GitRemote, on server: String) -> Bool {
        guard case .success(let json) = ForgejoCLI.api("repos/\(remote.path)", server: server),
              let repo = json as? [String: Any] else { return false }
        return ["ssh_url", "clone_url"].contains { field in
            guard let address = repo[field] as? String, let theirs = GitRemote(name: "", address: address) else { return false }
            return theirs.host == remote.host && theirs.port == remote.port
        }
    }
}

/// Runs `fj`. Only RasterHub's: another tool named `fj` (forgejo-cli) asks
/// for different arguments, so it counts as not installed.
nonisolated enum ForgejoCLI {
    enum Install: Equatable {
        case missing
        /// A different `fj`: Codeberg's forgejo-cli.
        case other
        case found(path: String, version: String)
    }

    /// Where `fj` is, or nil when it isn't installed.
    static var path: String? {
        if case .found(let path, _) = install { return path }
        return nil
    }

    /// Whether `fj` is installed, and which. Found once and kept; while
    /// it isn't, looked for again after a minute, or at `forget()`.
    static var install: Install {
        if let (known, at) = installed.withLock({ $0 }) {
            if case .found = known { return known }
            if Date().timeIntervalSince(at) < 60 { return known }
        }
        let found = lookUp()
        installed.withLock { $0 = (found, Date()) }
        return found
    }

    static func forget() { installed.withLock { $0 = nil } }

    private static let installed = OSAllocatedUnfairLock<(Install, Date)?>(initialState: nil)

    private static func lookUp() -> Install {
        guard let fj = Tools.path("fj") else { return .missing }
        guard let said = Tools.run(fj, ["--version"], environment: Tools.environment), said.hasPrefix("fj ") else { return .other }
        let version = said.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        return .found(path: fj, version: version.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Whether a server lets `fj`'s token change things, not just read
    /// them: Workbench only reads, but agents open and merge pull requests.
    /// Asks to open a pull request on a repo that can't exist, which a
    /// server turns down for a read-only token before it looks for the
    /// repo. Nil when it couldn't tell.
    static func canWrite(on server: String) -> Bool? {
        let probe = run(["api", "-X", "POST", "/repos/workbench-write-check/none/pulls", "--input", "-", "--host", server],
                        in: nil, input: Data("{}".utf8))
        switch probe {
        case .success: return true
        case .failure(.other(let said)) where said.contains("couldn't find"): return true
        case .failure(.other(let said)) where said.hasPrefix("HTTP 403"): return false
        default: return nil
        }
    }

    /// What `fj` printed, or why it couldn't answer. Blocks: call it off
    /// the main thread.
    static func run(_ arguments: [String], in root: URL?, input: Data? = nil) -> Result<Data, GitHubProblem> {
        guard let fj = path else { return .failure(.noCLI) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: fj)
        process.arguments = arguments + ["--color", "never"]
        process.currentDirectoryURL = root
        process.environment = Tools.environment
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        let feed = input.map { _ in Pipe() }
        process.standardInput = feed ?? FileHandle.nullDevice
        do { try process.run() } catch { return .failure(.other("The Forgejo CLI couldn't be started.")) }
        if let feed, let input {
            feed.fileHandleForWriting.write(input)
            try? feed.fileHandleForWriting.close()
        }
        let said = DispatchGroup()
        nonisolated(unsafe) var complaint = Data()
        said.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            complaint = errors.fileHandleForReading.readDataToEndOfFile()
            said.leave()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        said.wait()
        guard process.terminationStatus == 0 else {
            return .failure(problem(status: process.terminationStatus, stderr: String(decoding: complaint, as: UTF8.self)))
        }
        return .success(data)
    }

    /// A REST call, like "repos/owner/name/pulls/12", answered as JSON.
    static func api(_ path: String, server: String) -> Result<Any, GitHubProblem> {
        run(["api", "/" + path, "--host", server], in: nil).flatMap { data in
            guard let json = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else {
                return .failure(.other("Forgejo's answer couldn't be read."))
            }
            return .success(json)
        }
    }

    /// Why `fj` failed, from its exit status (4 is a login problem) and
    /// what it printed, which starts with the HTTP status for an API call.
    static func problem(status: Int32, stderr: String) -> GitHubProblem {
        let first = stderr.split(whereSeparator: \.isNewline).first.map(String.init)?
            .replacingOccurrences(of: "error: ", with: "") ?? ""
        if status == 4 || first.hasPrefix("HTTP 401") { return .signedOut }
        if first.hasPrefix("HTTP 404") { return .other("Forgejo couldn't find that.") }
        return .other(first.isEmpty ? "The Forgejo CLI didn't answer." : first)
    }

    /// A server `fj` is signed in to, and as whom.
    struct Account: Equatable, Sendable {
        var server: String
        var user: String?
    }

    /// The accounts in what `fj auth list` printed: a table with a header,
    /// and a star by the one used when none is named.
    ///
    ///        HOST               USER     AUTH  PROTOCOL
    ///     *  git.example.org    me       pat   https
    static func accounts(inAuthList text: String) -> [Account] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).filter { $0 != "*" }.map(String.init)
            guard let host = fields.first, host != "HOST", host.contains(".") else { return nil }
            return Account(server: host, user: fields.count > 1 ? fields[1] : nil)
        }
    }
}
