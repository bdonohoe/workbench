import BenchKit
import Foundation
import os
import Testing
@testable import Bench

/// Reading Forgejo: its REST API's JSON, as `fj api` passes it on, and
/// which of a folder's remotes it's asked about.
struct ForgejoHostTests {
    private func json(_ text: String) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
    }

    /// Trimmed from a real answer to `repos/{owner}/{name}/pulls/{base}/{head}`.
    private let merged = #"""
    {"number": 157, "title": "Use the new padlock", "state": "closed", "draft": false, "merged": true,
     "merged_at": "2026-12-20T19:48:08+01:00", "merge_commit_sha": "b7e0bc76d082",
     "html_url": "https://git.example.org/Team/app/pulls/157",
     "user": {"login": "brendan"}, "updated_at": "2026-12-20T18:48:10Z", "additions": 1487, "deletions": 336,
     "labels": [{"name": "Kind/Feature", "color": "0288d1"}], "requested_reviewers": [{"login": "matt"}],
     "head": {"label": "new-symbols", "ref": "new-symbols", "sha": "57396aab2668",
              "repo": {"full_name": "Team/app", "owner": {"login": "Team"}}},
     "base": {"label": "main", "ref": "main", "repo": {"full_name": "Team/app", "owner": {"login": "Team"}}}}
    """#

    /// A pull request from a fork whose branch has since been deleted.
    private let fromGoneFork = #"""
    {"number": 115, "title": "Try a fork", "state": "closed", "draft": false, "merged": false,
     "html_url": "https://git.example.org/Team/app/pulls/115", "user": {"login": "claude"},
     "head": {"label": "fork-test", "ref": "refs/pull/115/head", "sha": "59de69b4a2", "repo": null},
     "base": {"ref": "main", "repo": {"owner": {"login": "Team"}}}}
    """#

    @Test func readsAMergedPullRequest() throws {
        let info = try #require(ForgejoHost.pullRequestInfo(json(merged)))
        #expect(info.number == 157)
        #expect(info.state == .merged)
        #expect(info.headCommit == "57396aab2668")
        #expect(info.base == "main")
        #expect(info.mergeCommit == "b7e0bc76d082")
        #expect(info.mergedAt == Date(timeIntervalSince1970: 1_797_792_488))
        #expect(info.url.absoluteString == "https://git.example.org/Team/app/pulls/157")
    }

    @Test func tellsOpenDraftAndClosedApart() throws {
        var pull = json(merged)
        pull["merged"] = false
        #expect(ForgejoHost.pullRequestInfo(pull)?.state == .closed)
        pull["state"] = "open"
        #expect(ForgejoHost.pullRequestInfo(pull)?.state == .open)
        pull["draft"] = true
        #expect(ForgejoHost.pullRequestInfo(pull)?.state == .draft)
    }

    @Test func readsAPullRequestForTheGitHubPage() throws {
        let pull = try #require(ForgejoHost.pullRequest(json(merged)))
        #expect(pull.head == "new-symbols")
        #expect(pull.base == "main")
        #expect(pull.forkOwner == nil)
        #expect(pull.author == "brendan")
        #expect(pull.labels == ["Kind/Feature"])
        #expect(pull.labelColors == ["Kind/Feature": "0288d1"])
        #expect(pull.reviewers == ["matt"])
        #expect(pull.additions == 1487)
    }

    @Test func aGoneForksBranchKeepsItsName() throws {
        let pull = try #require(ForgejoHost.pullRequest(json(fromGoneFork)))
        #expect(pull.head == "fork-test")
        #expect(pull.forkOwner == "claude")
        // Its branch can still be found by name.
        #expect(ForgejoHost.isHead(of: json(fromGoneFork), branch: "fork-test", owner: "claude"))
        #expect(!ForgejoHost.isHead(of: json(fromGoneFork), branch: "other", owner: "claude"))
    }

    @Test func findsABranchByItsOwnerToo() {
        #expect(ForgejoHost.isHead(of: json(merged), branch: "new-symbols", owner: "team"))
        #expect(!ForgejoHost.isHead(of: json(merged), branch: "new-symbols", owner: "claude"))
    }

    private func pull(_ number: Int, _ branch: String, into base: String = "main", state: String = "closed", owner: String = "Team") -> [String: Any] {
        ["number": number, "state": state, "head": ["ref": branch, "repo": ["owner": ["login": owner]]], "base": ["ref": base]]
    }

    /// What `find` picks when the server has these answers, by path, and
    /// what it asked for.
    private func find(_ branch: String, base: String? = "origin/main", _ answers: [String: Any]) -> (number: Int?, asked: [String]) {
        var asked: [String] = []
        let found = ForgejoHost.find(branch: branch, owner: "Team", base: base, in: "Team/app") { path in
            asked.append(path)
            return answers.first { path.hasSuffix($0.key) }?.value
        }
        return (found?["number"] as? Int, asked)
    }

    @Test func findsAPullRequestIntoAnyBase() {
        #expect(find("fix", ["head=fix": [pull(3, "fix", into: "develop", state: "open")]]).number == 3)
        // Among open ones, the one into the project's base.
        let both = [pull(4, "fix", into: "develop", state: "open"), pull(3, "fix", into: "release/1.0", state: "open")]
        #expect(find("fix", base: "origin/release/1.0", ["head=fix": both]).number == 3)
        #expect(find("fix", base: "release/1.0", ["head=fix": both]).number == 3)
        #expect(find("fix", base: nil, ["head=fix": both]).number == 4)
    }

    @Test func aReusedBranchShowsItsOpenPullRequestThenItsNewest() {
        #expect(find("dev", ["head=dev": [pull(10, "dev"), pull(20, "dev", state: "open"), pull(30, "dev")]]).number == 20)
        #expect(find("dev", ["head=dev": [pull(109, "dev"), pull(111, "dev"), pull(110, "dev")]]).number == 111)
        // Even when the older one was into the project's base.
        #expect(find("dev", ["head=dev": [pull(10, "dev"), pull(20, "dev", into: "develop")]]).number == 20)
        // Someone else's branch of the same name isn't this one.
        #expect(find("dev", ["head=dev": [pull(40, "dev", state: "open", owner: "claude")]]).number == nil)
        // A pull request the server couldn't read doesn't hide the others.
        #expect(find("dev", ["head=dev": [NSNull(), pull(20, "dev")] as [Any]]).number == 20)
    }

    @Test func escapesABranchsName() {
        let (number, asked) = find("fix/#12-50%", ["head=fix%2F%2312-50%25": [pull(12, "fix/#12-50%")]])
        #expect(number == 12)
        #expect(asked.count == 1)
    }

    @Test func findsAForksPullRequestByItsNumber() {
        let fork = pull(12, "fix-crash", state: "open", owner: "alice")
        #expect(find("pr-12", ["head=pr-12": [Any](), "pulls/12": fork]).number == 12)
        // A branch really called that comes first.
        #expect(find("pr-12", ["head=pr-12": [pull(30, "pr-12")], "pulls/12": fork]).number == 30)
        #expect(find("pr-notes", ["head=pr-notes": [Any]()]).asked.count == 1)
    }

    /// Before Forgejo's list took a head branch, it gave every branch's.
    @Test func olderServersAreAskedByBaseAndHead() {
        let recent = ["head=old": [pull(90, "other")]] as [String: Any]
        let answers = recent.merging(["pulls/release%2F1.0/Team:old": pull(5, "old", into: "release/1.0")]) { $1 }
        #expect(find("old", base: "origin/release/1.0", answers).number == 5)
        // Not when the list just has nothing, nor when it couldn't be read.
        #expect(find("old", ["head=old": [Any]()]).asked.count == 1)
        #expect(find("old", [:]).asked.count == 1)
    }

    @Test func knowsTheBaseBranchByItsWholeName() {
        #expect(PullRequests.isBase("main", of: "origin/main"))
        #expect(PullRequests.isBase("main", of: "main"))
        #expect(PullRequests.isBase("release/1.0", of: "origin/release/1.0"))
        #expect(PullRequests.isBase("release/1.0", of: "release/1.0"))
        #expect(!PullRequests.isBase("1.0", of: "origin/release/1.0"))
        #expect(!PullRequests.isBase("fix", of: "origin/main"))
        #expect(!PullRequests.isBase("fix", of: nil))
    }

    @Test func sumsUpTheChecks() {
        let combined = json(#"""
        {"state": "failure", "statuses": [
          {"context": "ci / build", "status": "success"}, {"context": "ci / lint", "status": "warning"},
          {"context": "ci / ios", "status": "failure"}, {"context": "ci / deploy", "status": "pending"}]}
        """#)
        func checks(_ combined: [String: Any]) -> ForgejoHost.Checks {
            ForgejoHost.checks(combined["statuses"] as? [[String: Any]] ?? [])
        }
        #expect(checks(combined) == .init(state: .failing, passed: 2, total: 4, failing: ["ci / ios"]))

        let running = json(#"{"statuses": [{"context": "a", "status": "success"}, {"context": "b", "status": "pending"}]}"#)
        #expect(checks(running).state == .pending)
        #expect(checks(json(#"{"statuses": []}"#)).state == .none)
    }

    /// Each page's state and total are its own, and a server may cap a
    /// page below what was asked for.
    @Test func readsEveryPageOfChecks() throws {
        let pages = [
            json(#"{"state": "success", "total_count": 2, "statuses": [{"context": "a", "status": "success"}, {"context": "b", "status": "success"}]}"#),
            json(#"{"state": "failure", "total_count": 1, "statuses": [{"context": "c", "status": "failure"}]}"#),
            json(#"{"state": "", "total_count": 0, "statuses": null}"#),
        ]
        let all = try #require(ForgejoHost.allStatuses { pages[$0 - 1] })
        #expect(ForgejoHost.checks(all) == .init(state: .failing, passed: 2, total: 3, failing: ["c"]))
        // A page that can't be read leaves nothing to go by.
        #expect(ForgejoHost.allStatuses { $0 == 1 ? pages[0] : nil } == nil)
        // Nor does a server that never runs out.
        #expect(ForgejoHost.allStatuses { _ in pages[0] } == nil)
    }

    @Test func readsAnIssue() throws {
        let issue = try #require(ForgejoHost.issue(json(#"""
        {"number": 156, "title": "Unlock should toggle", "html_url": "https://git.example.org/Team/app/issues/156",
         "updated_at": "2026-12-20T17:42:51+01:00", "user": {"login": "brendan"}, "assignees": [{"login": "claude"}],
         "labels": [{"name": "Kind/Bug", "color": "#ee0701"}], "pull_request": null}
        """#)))
        #expect(issue.number == 156)
        #expect(issue.labels == ["Kind/Bug"])
        #expect(issue.labelColors == ["Kind/Bug": "ee0701"])
        #expect(issue.assignees == ["claude"])
        #expect(issue.isBug)
    }

    @Test func asksUpstreamFirstThenOrigin() {
        let remotes = GitRemote.all(in: """
        backup\thttps://git.example.org/me/app.git (fetch)
        origin\tssh://git@ssh.example.org:2222/claude/app.git (fetch)
        upstream\tssh://git@ssh.example.org:2222/Team/app.git (fetch)
        """)
        #expect(ForgejoHost.ordered(remotes).map(\.name) == ["upstream", "origin", "backup"])
    }

    /// The remote chosen from a listing, when git.example.org is the
    /// Forgejo server.
    private func base(_ listing: String) -> String? {
        let remotes = GitRemote.all(in: listing)
        let forgejo = remotes.filter { $0.host == "git.example.org" }.map { (remote: $0, server: $0.host) }
        return ForgejoHost.base(of: remotes, on: forgejo)?.remote.name
    }

    @Test func originSaysWhoseTheRepoIs() {
        let mirror = "backup\thttps://git.example.org/me/app.git (fetch)\n"
        #expect(base(mirror + "origin\tgit@github.com:me/app.git (fetch)") == nil)
        #expect(base(mirror + "origin\tssh://git@ssh.github.com:443/me/app.git (fetch)") == nil)
        // Pushed to Forgejo, though it began on GitHub.
        #expect(base("origin\thttps://git.example.org/me/app.git (fetch)\nupstream\thttps://github.com/them/app.git (fetch)") == "origin")
        // A fork on the same server reads from what it's a fork of.
        #expect(base("origin\thttps://git.example.org/me/app.git (fetch)\nupstream\thttps://git.example.org/Team/app.git (fetch)") == "upstream")
    }

    @Test func withoutAnOriginTheFirstHostedRemoteDecides() {
        #expect(base("forge\thttps://git.example.org/me/app.git (fetch)\nhub\thttps://github.com/me/app.git (fetch)") == "forge")
        #expect(base("upstream\thttps://github.com/me/app.git (fetch)\nforge\thttps://git.example.org/me/app.git (fetch)") == nil)
        #expect(base("nas\thttps://nas.example.org/me/app.git (fetch)\nforge\thttps://git.example.org/me/app.git (fetch)") == "forge")
        #expect(base("") == nil)
    }

    private let overSSH = GitRemote(name: "origin", host: "ssh.example.org", port: 2222, path: "Team/app")

    @Test func asksAgainAfterAFailedLookup() async {
        let online = OSAllocatedUnfairLock(initialState: false)
        let servers = ForgejoServers(keepsMisses: 0) { _, _ in online.withLock { $0 } }
        #expect(await servers.server(for: overSSH, among: ["git.example.org"]) == nil)
        online.withLock { $0 = true }
        #expect(await servers.server(for: overSSH, among: ["git.example.org"]) == "git.example.org")
    }

    @Test func aMissingRepoDoesntHideTheOthersOnItsHost() async {
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let servers = ForgejoServers { _, remote in
            asked.withLock { $0 += 1 }
            return remote.path == "Team/app"
        }
        let gone = GitRemote(name: "origin", host: "ssh.example.org", port: 2222, path: "Team/gone")
        #expect(await servers.server(for: gone, among: ["git.example.org"]) == nil)
        // Not asked about again right away.
        #expect(await servers.server(for: gone, among: ["git.example.org"]) == nil)
        #expect(asked.withLock { $0 } == 1)
        #expect(await servers.server(for: overSSH, among: ["git.example.org"]) == "git.example.org")
    }

    /// Code that can't wait keeps the last answer while hosts are worked
    /// out again, but a tab about to open waits for the new one.
    @Test func forgettingKeepsTheLastAnswerUntilTheNext() async {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString)
        #expect(!CodeHosts.isSettled(folder))
        await CodeHosts.settle(folder, within: .seconds(60))
        #expect(CodeHosts.known(folder) != nil)
        await CodeHosts.forget()
        #expect(!CodeHosts.isSettled(folder))
        #expect(CodeHosts.known(folder) != nil)
        await CodeHosts.settle(folder, within: .seconds(60))
        #expect(CodeHosts.isSettled(folder))
    }

    @Test func readsTheSignedInServers() {
        let table = """
           HOST               USER     AUTH  PROTOCOL
        *  git.example.org    brendan  pat   https
           forge.example.com  claude   pat   ssh
        """
        #expect(ForgejoCLI.accounts(inAuthList: table).map(\.server) == ["git.example.org", "forge.example.com"])
        #expect(ForgejoCLI.accounts(inAuthList: table).map(\.user) == ["brendan", "claude"])
        #expect(ForgejoCLI.accounts(inAuthList: "You are not signed in to any Forgejo hosts. Run `fj auth login`.") == [])
    }

    @Test func readsServersWithoutADotAndTheListForAnAccount() {
        let table = """
           HOST          USER  AUTH  PROTOCOL
        *  forge         me    pat   https
           nas:3000      me    pat   https
        """
        #expect(ForgejoCLI.accounts(inAuthList: table).map(\.server) == ["forge", "nas:3000"])
        // What fj prints instead when FJ_ACCOUNT is set.
        let named = "git.example.org: 0 profile(s); default: legacy\nnas:3000: 2 profile(s); default: me\n"
        #expect(ForgejoCLI.accounts(inAuthList: named).map(\.server) == ["git.example.org", "nas:3000"])
    }

    @Test func tellsARevokedTokenFromAReadOnlyOne() {
        #expect(ForgejoCLI.access(.success(())) == .write)
        #expect(ForgejoCLI.access(.failure(ForgejoCLI.problem(status: 1, stderr: "HTTP 404 Not Found"))) == .write)
        #expect(ForgejoCLI.access(.failure(ForgejoCLI.problem(status: 1, stderr: "HTTP 403 Forbidden"))) == .read)
        #expect(ForgejoCLI.access(.failure(ForgejoCLI.problem(status: 1, stderr: "HTTP 401 Unauthorized"))) == .refused)
        #expect(ForgejoCLI.access(.failure(ForgejoCLI.problem(status: 1, stderr: "error: sending HTTP request"))) == .unknown)

        let login = ForgejoAccount.Login(server: "git.example.org", user: "me", access: .refused)
        let row = SetupCheck.forgejoRow(for: .connected(version: "1", [login]))
        guard case .skipped(let said) = row?.0 else { Issue.record("a revoked token looks fine"); return }
        #expect(said.contains("no longer accepts"))
    }

    @Test func takesEachReviewersLastWord() {
        func review(_ login: String, _ state: String, dismissed: Bool = false) -> [String: Any] {
            ["user": ["login": login], "state": state, "dismissed": dismissed]
        }
        #expect(ForgejoHost.review([]) == .none)
        #expect(ForgejoHost.review([review("a", "COMMENT"), review("b", "REQUEST_REVIEW")]) == .none)
        #expect(ForgejoHost.review([review("a", "REQUEST_CHANGES"), review("a", "APPROVED"), review("a", "COMMENT")]) == .approved)
        #expect(ForgejoHost.review([review("a", "APPROVED"), review("b", "REQUEST_CHANGES")]) == .changesRequested)
        #expect(ForgejoHost.review([review("a", "REQUEST_CHANGES", dismissed: true)]) == .none)
    }

    /// In a fork's clone, a branch may be the main repo's or another fork's.
    @Test func goesByWhereABranchIsPushed() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("owners-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = GitClient(root: root)
        func config(_ key: String, _ value: String) async throws { _ = try await git.run(["config", key, value]) }
        func owners(_ branch: String) -> [String] { ForgejoHost.owners(ofBranch: branch, in: root, orElse: "me") }
        _ = try await git.run(["init", "-q"])
        _ = try await git.run(["remote", "add", "origin", "https://git.example.org/me/app.git"])
        _ = try await git.run(["remote", "add", "upstream", "ssh://git@ssh.example.org:2222/Team/app.git"])
        #expect(owners("mine") == ["me"])

        try await config("branch.theirs.remote", "upstream")
        try await config("branch.theirs.merge", "refs/heads/theirs")
        #expect(owners("theirs") == ["Team", "me"])
        // Started from upstream's main, which it isn't pushed to.
        try await config("branch.fix.remote", "upstream")
        try await config("branch.fix.merge", "refs/heads/main")
        #expect(owners("fix") == ["me"])
        // A fork with no remote of its own.
        try await config("branch.pr-12.pushRemote", "https://git.example.org/alice/app.git")
        #expect(owners("pr-12") == ["alice", "me"])
        // Pushing to the fork unless told otherwise doesn't make it theirs.
        try await config("remote.pushDefault", "origin")
        #expect(owners("theirs") == ["Team", "me"])
        #expect(owners("mine") == ["me"])
    }

    @Test func aCheckedOutPullRequestFollowsItsBranch() throws {
        var pull = json(merged)
        let own = try #require(ForgejoHost.source(of: pull, in: "Team/app", remote: "upstream", overSSH: true))
        #expect(own == ("upstream", "new-symbols"))

        pull["head"] = ["ref": "fix-crash", "repo": ["full_name": "alice/app", "ssh_url": "ssh://git@ssh.example.org:2222/alice/app.git",
                                                    "clone_url": "https://git.example.org/alice/app.git"]]
        #expect(ForgejoHost.source(of: pull, in: "Team/app", remote: "origin", overSSH: true)! == ("ssh://git@ssh.example.org:2222/alice/app.git", "fix-crash"))
        #expect(ForgejoHost.source(of: pull, in: "Team/app", remote: "origin", overSSH: false)! == ("https://git.example.org/alice/app.git", "fix-crash"))
        #expect(ForgejoHost.source(of: json(fromGoneFork), in: "Team/app", remote: "origin", overSSH: true) == nil)
    }

    /// The New Tab page asks again, so a sign-in since shows its button.
    @MainActor @Test func looksAgainAtAFolderOnNoHost() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("look-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = GitClient(root: root)
        _ = try await git.run(["init", "-q"])
        let repos = GitHubRepos()
        await repos.look(at: root)
        #expect(!repos.isHosted(root))
        _ = try await git.run(["remote", "add", "origin", "https://github.com/me/app.git"])
        await repos.look(at: root)
        #expect(repos.isHosted(root))
    }

    @Test func saysWhyFjFailed() {
        #expect(ForgejoCLI.problem(status: 4, stderr: "error: not authenticated") == .signedOut)
        #expect(ForgejoCLI.problem(status: 1, stderr: "HTTP 401 Unauthorized\n{}") == .signedOut)
        #expect(ForgejoCLI.problem(status: 1, stderr: "HTTP 404 Not Found\n{}") == .other("Forgejo couldn't find that."))
        #expect(ForgejoCLI.problem(status: 1, stderr: "error: sending HTTP request") == .other("sending HTTP request"))
    }
}
