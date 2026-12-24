import BenchKit
import Foundation
import Testing

private let forgejo = HostCommands.forgejo(server: "git.example.org", repo: "o/r")

@Test func githubCommandsAreGhAndNeedNoNote() {
    #expect(HostCommands.github.issueView(7) == "gh issue view 7 --comments")
    #expect(HostCommands.github.note == nil)
}

@Test func forgejoCommandsAreFj() {
    #expect(forgejo.issueView(7) == "fj issue view 7 --comments")
    #expect(forgejo.pullRequestChecks(3) == "fj pr checks 3")
    #expect(forgejo.failedRunLog == "fj run view <run id> --log-failed")
}

@Test func forgejoPromptsUseFj() {
    let issue = GitHubIssue(number: 7, title: "Crash on launch", url: URL(string: "https://git.example.org/o/r/issues/7")!)
    #expect(issue.prompt(forgejo).contains("`fj issue view 7 --comments`"))
    let pr = GitHubPullRequest(number: 3, title: "Keep the window size", url: URL(string: "https://git.example.org/o/r/pulls/3")!,
                               head: "keep-size", base: "main")
    let review = pr.prompt(for: .review, host: forgejo)
    #expect(review.contains("`fj pr diff 3`"))
    #expect(review.contains("don't post anything to Forgejo"))
    #expect(!pr.prompt(for: .comments, host: forgejo).contains("gh "))
}

@Test func theForgejoNoteSaysToUseFj() {
    let note = forgejo.note ?? ""
    #expect(note.hasPrefix("This repo is on Forgejo (git.example.org, o/r), not GitHub. Reach it with fj, not gh or tea"))
    #expect(!note.contains("-H "))
    let fork = HostCommands.forgejo(server: "git.example.org", repo: "o/r", headOwner: "me")
    #expect(fork.note?.contains("`-H me:<branch>`") == true)
}
