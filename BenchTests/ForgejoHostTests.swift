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

    @Test func saysWhyFjFailed() {
        #expect(ForgejoCLI.problem(status: 4, stderr: "error: not authenticated") == .signedOut)
        #expect(ForgejoCLI.problem(status: 1, stderr: "HTTP 401 Unauthorized\n{}") == .signedOut)
        #expect(ForgejoCLI.problem(status: 1, stderr: "HTTP 404 Not Found\n{}") == .other("Forgejo couldn't find that."))
        #expect(ForgejoCLI.problem(status: 1, stderr: "error: sending HTTP request") == .other("sending HTTP request"))
    }
}
