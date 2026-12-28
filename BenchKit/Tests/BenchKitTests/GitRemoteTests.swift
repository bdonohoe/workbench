import Foundation
import Testing
@testable import BenchKit

@Test func readsEachSpellingOfARemote() {
    let short = GitRemote(name: "origin", address: "git@github.com:mattbirchler/workbench.git")
    #expect(short == GitRemote(name: "origin", host: "github.com", path: "mattbirchler/workbench"))
    #expect(short?.slug == "mattbirchler/workbench")

    let https = GitRemote(name: "origin", address: "https://github.com/mattbirchler/workbench.git/")
    #expect(https?.host == "github.com")
    #expect(https?.slug == "mattbirchler/workbench")

    // A Forgejo server whose SSH runs on a host and port of its own.
    let ssh = GitRemote(name: "origin", address: "ssh://git@forgessh.example.org:2222/SallyPort/sallyport.git")
    #expect(ssh?.host == "forgessh.example.org")
    #expect(ssh?.port == 2222)
    #expect(ssh?.owner == "SallyPort")
    #expect(ssh?.repo == "sallyport")

    #expect(GitRemote(name: "o", address: "HTTPS://Git.Example.org:3000/o/r")?.host == "git.example.org")
    #expect(GitRemote(name: "o", address: "https://git.example.org:3000/o/r")?.port == 3000)
    #expect(GitRemote(name: "o", address: "example.org:o/r.git")?.host == "example.org")
}

@Test func keepsAWholeLongerPath() {
    // A host served from a subfolder, or a group within a group.
    let remote = GitRemote(name: "origin", address: "https://example.org/git/team/app.git")
    #expect(remote?.path == "git/team/app")
    #expect(remote?.owner == "team")
    #expect(remote?.repo == "app")
}

@Test func skipsAddressesThatArentOnAServer() {
    #expect(GitRemote(name: "o", address: "/Users/me/Source/app") == nil)
    #expect(GitRemote(name: "o", address: "../app") == nil)
    #expect(GitRemote(name: "o", address: "./dir:with/colon") == nil)
    #expect(GitRemote(name: "o", address: "file:///Users/me/app.git") == nil)
    #expect(GitRemote(name: "o", address: "https://github.com/only-owner") == nil)
    #expect(GitRemote(name: "o", address: "") == nil)
}

@Test func listsEachRemoteOnce() {
    let listing = """
    origin\tgit@github.com:matt/workbench.git (fetch)
    origin\tgit@github.com:matt/workbench.git (push)
    upstream\thttps://github.com/mattbirchler/workbench.git (fetch)
    upstream\thttps://github.com/mattbirchler/workbench.git (push)
    forge\tssh://git@forgessh.example.org:2222/matt/workbench.git (fetch)
    forge\thttps://forgejo.example.org/matt/workbench.git (push)
    local\t/Users/matt/Backups/workbench.git (fetch)
    """
    let remotes = GitRemote.all(in: listing)
    #expect(remotes.map(\.name) == ["origin", "upstream", "forge"])
    #expect(remotes.map(\.host) == ["github.com", "github.com", "forgessh.example.org"])
}
