import SwiftUI

/// Settings > Integrations > Forgejo: the servers `fj` is signed in to,
/// or what it takes to get there. Like GitHub, there's nothing to connect
/// here: Workbench reads Forgejo through RasterHub's `fj` and its logins.
struct ForgejoSettings: View {
    @State private var account = ForgejoAccount.shared

    var body: some View {
        SettingsGroup(title: "Forgejo",
                      footer: "For repos on a Forgejo server, Workbench reads issues, pull requests, and checks through fj, and tells agents to use it instead of gh. Anything posted to Forgejo comes from an agent you started.") {
            switch account.state {
            case .unknown:
                SettingsRow(title: "Checking the Forgejo CLI…") {
                    ProgressView().controlSize(.small)
                }
            case .connected(_, let logins):
                ForEach(logins, id: \.server) { login in
                    row(for: login)
                }
            case .signedOut:
                SettingsRow(title: "Not signed in",
                            detail: "Run fj auth login in a terminal, then check again.",
                            more: "fj is installed but has no server to use. Give it a token that can write to repositories and issues, since agents open and merge pull requests with it.") {
                    HStack(spacing: 8) {
                        copy("fj auth login")
                        recheck
                    }
                }
            case .otherCLI:
                SettingsRow(title: "A different fj is installed",
                            detail: "The installed fj is Codeberg's forgejo-cli, and Workbench uses RasterHub's. Uninstall it first, then install RasterHub's.",
                            more: "Both install a command named fj, which take different arguments, so only one can be on your PATH. If you didn't install forgejo-cli with Homebrew, remove it the way you installed it (cargo uninstall forgejo-cli, for one), then run brew install rasterstate/tap/fj.") {
                    HStack(spacing: 8) {
                        copy("brew uninstall forgejo-cli && brew install rasterstate/tap/fj")
                        recheck
                    }
                }
            case .noCLI:
                SettingsRow(title: "Forgejo CLI not installed",
                            detail: "Only needed for repos on Forgejo. Install it with brew install rasterstate/tap/fj, then sign in with fj auth login.",
                            more: "Workbench reads Forgejo through fj, RasterHub's Forgejo CLI, which is also what agents use to open pull requests there. Without Homebrew, get it from rasterhub.com/rasterstate/fj.") {
                    HStack(spacing: 8) {
                        copy("brew install rasterstate/tap/fj")
                        recheck
                    }
                }
            }
        }
        .animation(Theme.Motion.layout, value: account.state)
        .task { await account.refresh() }
    }

    @ViewBuilder private func row(for login: ForgejoAccount.Login) -> some View {
        let who = login.user.map { "Connected to \(login.server) as \($0)" } ?? "Connected to \(login.server)"
        if login.access == .refused {
            SettingsRow(title: "Signed out of \(login.server)",
                        detail: "The server doesn't accept fj's token any more. Sign in again with a new one.",
                        more: "The token was revoked or has expired. Make one that can write to repositories and issues on \(login.server), since agents open and merge pull requests with it.") {
                HStack(spacing: 8) {
                    copy("fj auth login --host \(login.server)")
                    recheck
                }
            }
        } else if login.access == .read {
            SettingsRow(title: who,
                        detail: "Its token can only read, so agents can't open or merge pull requests.",
                        more: "Make a token that can write to repositories and issues on \(login.server), then sign in again with it.") {
                HStack(spacing: 8) {
                    copy("fj auth login --host \(login.server)")
                    recheck
                }
            }
        } else {
            SettingsRow(title: who,
                        detail: "Start agents from a repo's open issues and pull requests.",
                        more: "Workbench uses fj's own sign-in, so there's no key to add here. To use another account, run fj auth login --host \(login.server) in a terminal.") {
                recheck
            }
        }
    }

    private func copy(_ command: String) -> some View {
        Button("Copy Command") { Toasts.shared.copy(command, saying: "Command copied") }
            .fixedSize()
    }

    @ViewBuilder private var recheck: some View {
        if account.isChecking {
            ProgressView().controlSize(.small)
        } else {
            Button("Check Again") { Task { await account.refresh() } }
                .fixedSize()
        }
    }
}
