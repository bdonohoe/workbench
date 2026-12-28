import Foundation

// Lending an SSH agent: a Mac you're looking at from another Mac can ask
// the Mac in front of you to sign with its SSH keys, the way `ssh -A` does,
// so the keys never leave it and whatever approves their use there still
// does.
//
// The Mac being looked at (the borrower) keeps a socket that its tabs and
// git find as `SSH_AUTH_SOCK`. Each program that connects to it becomes a
// stream inside the companion connection, opened by the borrower, and the
// Mac in front of you (the lender) connects each one to its own agent. The
// streams are `TunnelFrame`s driven by a `TunnelMux`, as previews are, with
// the roles the other way round and the port unused.

extension CompanionFeature {
    /// Lending this client's SSH agent to the Mac (`ServerMessage.sshAgent`,
    /// `ClientMessage.sshAgent`). A client asks for it only when it has
    /// been told to lend, and the Mac uses it only when told to borrow.
    public static let sshAgent = "sshAgent"
}

public enum SSHAgentSocket {
    /// The agent socket ssh would use, from what `ssh -G <host>` printed:
    /// its `IdentityAgent` when the config names one, and `SSH_AUTH_SOCK`
    /// otherwise. Nil when there's none, or the config says `none`.
    public static func path(fromSSHConfig output: String, environment: [String: String]) -> String? {
        let fromEnvironment = environment["SSH_AUTH_SOCK"].flatMap { $0.isEmpty ? nil : $0 }
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2, parts[0].lowercased() == "identityagent" else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            if value.lowercased() == "none" { return nil }
            if value == "SSH_AUTH_SOCK" { return fromEnvironment }
            // ssh has already expanded `~`. A variable is left as written.
            if value.hasPrefix("$") {
                let name = value.dropFirst().trimmingCharacters(in: CharacterSet(charactersIn: "{}"))
                return environment[name].flatMap { $0.isEmpty ? nil : $0 }
            }
            return value.isEmpty ? fromEnvironment : value
        }
        return fromEnvironment
    }
}
