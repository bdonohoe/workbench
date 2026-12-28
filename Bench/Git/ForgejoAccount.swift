import Foundation
import Observation

/// Who `fj` is signed in as on each Forgejo server, and whether each token
/// can write. Workbench keeps no Forgejo login of its own: like GitHub's
/// (`GitHubAccount`), this only reports the CLI's.
@MainActor @Observable
final class ForgejoAccount {
    static let shared = ForgejoAccount()

    struct Login: Equatable, Sendable {
        var server: String
        var user: String?
        var access: Access
    }

    /// What a server lets the token do.
    nonisolated enum Access: Equatable, Sendable {
        /// Open and merge pull requests, which agents do.
        case write
        /// Only read.
        case read
        /// Nothing: it was revoked, or has expired.
        case refused
        /// The server couldn't say.
        case unknown
    }

    enum State: Equatable, Sendable {
        /// Not asked yet.
        case unknown
        case noCLI
        /// A different `fj`: Codeberg's forgejo-cli.
        case otherCLI
        case signedOut(version: String)
        case connected(version: String, [Login])
    }

    private(set) var state: State = .unknown
    private(set) var isChecking = false

    /// Asks `fj` again, after anything it remembered is forgotten, so a
    /// sign-in or a new token since shows up.
    func refresh() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        await CodeHosts.forget()
        state = await Task.detached(priority: .userInitiated) { Self.read() }.value
    }

    /// Where `fj` stands now. Blocks: call it off the main thread.
    nonisolated static func read() -> State {
        #if DEBUG
        // BENCH_FJ_STATE shows a state without changing fj's setup, for
        // testing: missing, other, signedOut, readOnly, or refused.
        if let forced = ProcessInfo.processInfo.environment["BENCH_FJ_STATE"] {
            switch forced {
            case "missing": return .noCLI
            case "other": return .otherCLI
            case "signedOut": return .signedOut(version: "0.8.4")
            case "readOnly": return .connected(version: "0.8.4", [Login(server: "git.example.org", user: "me", access: .read)])
            case "refused": return .connected(version: "0.8.4", [Login(server: "git.example.org", user: "me", access: .refused)])
            default: break
            }
        }
        #endif
        switch ForgejoCLI.install {
        case .missing: return .noCLI
        case .other: return .otherCLI
        case .found(_, let version):
            let listed = (try? ForgejoCLI.run(["auth", "list"], in: nil).get()).map { String(decoding: $0, as: UTF8.self) } ?? ""
            let accounts = ForgejoCLI.accounts(inAuthList: listed)
            guard !accounts.isEmpty else { return .signedOut(version: version) }
            return .connected(version: version, accounts.map { account in
                Login(server: account.server, user: account.user, access: ForgejoCLI.access(on: account.server))
            })
        }
    }
}
