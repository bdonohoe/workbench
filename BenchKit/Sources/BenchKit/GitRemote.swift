import Foundation

/// One of a repo's git remotes, read from its address: the server it's on
/// and the repo's owner and name there. Any host, in each way git spells
/// an address: "git@host:owner/name.git", "ssh://git@host:2222/owner/name",
/// or "https://host/owner/name".
public struct GitRemote: Equatable, Hashable, Sendable {
    /// The remote's name, like "origin".
    public var name: String
    /// The server, lowercased, without a user or port. For an SSH address
    /// it's the SSH server, which isn't always where the host's website is.
    public var host: String
    public var port: Int?
    /// The repo's path on the server, without ".git", like "owner/name".
    /// Usually two parts, but a host served from a subfolder, or one with
    /// nested groups, has more.
    public var path: String

    /// The second-to-last part of the path.
    public var owner: String { String(path.split(separator: "/").dropLast().last ?? "") }
    /// The last part of the path.
    public var repo: String { String(path.split(separator: "/").last ?? "") }
    /// "owner/name".
    public var slug: String { "\(owner)/\(repo)" }

    public init(name: String, host: String, port: Int? = nil, path: String) {
        self.name = name
        self.host = host
        self.port = port
        self.path = path
    }

    /// Nil for an address that isn't on a server, like a folder on this
    /// Mac, or one without both an owner and a name.
    public init?(name: String, address: String) {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        var host: String
        var port: Int?
        var path: String
        if text.contains("://") {
            guard let url = URL(string: text), url.scheme?.lowercased() != "file", let found = url.host(), !found.isEmpty else { return nil }
            host = found
            port = url.port
            path = url.path(percentEncoded: false)
        } else {
            // The short SSH spelling, "[user@]host:path". A colon after a
            // slash is a folder's name, not a host.
            guard let colon = text.firstIndex(of: ":"), !text[..<colon].contains("/") else { return nil }
            host = String(text[..<colon])
            if let at = host.lastIndex(of: "@") { host = String(host[host.index(after: at)...]) }
            path = String(text[text.index(after: colon)...])
        }
        host = host.lowercased()
        while path.hasPrefix("/") { path.removeFirst() }
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix(".git") { path.removeLast(4) }
        let parts = path.split(separator: "/")
        guard !host.isEmpty, parts.count >= 2, parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        self.init(name: name, host: host, port: port, path: parts.joined(separator: "/"))
    }

    /// The remotes in what `git remote -v` printed, in git's order and
    /// without repeats. Where a remote fetches from one address and pushes
    /// to another, the fetch address is the one kept.
    public static func all(in listing: String) -> [GitRemote] {
        var found: [GitRemote] = []
        for line in listing.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            guard fields.count >= 2 else { continue }
            let name = String(fields[0])
            guard !found.contains(where: { $0.name == name }),
                  let remote = GitRemote(name: name, address: String(fields[1])) else { continue }
            found.append(remote)
        }
        return found
    }
}
