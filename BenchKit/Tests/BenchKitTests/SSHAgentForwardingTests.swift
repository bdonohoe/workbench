import Foundation
import Testing
@testable import BenchKit

/// Which agent a Mac lends: the one ssh itself would use there.
struct SSHAgentForwardingTests {
    private let environment = ["SSH_AUTH_SOCK": "/tmp/launchd/Listeners", "OTHER": "/tmp/other.sock"]

    @Test func usesTheAgentTheConfigNames() {
        let printed = "host mini\nidentityagent /Users/me/.keys/agent.sock\nforwardagent no\n"
        #expect(SSHAgentSocket.path(fromSSHConfig: printed, environment: environment) == "/Users/me/.keys/agent.sock")
    }

    @Test func keepsSpacesInThePath() {
        let printed = "identityagent /Users/me/Library/Group Containers/keys/agent.sock\n"
        #expect(SSHAgentSocket.path(fromSSHConfig: printed, environment: environment)
            == "/Users/me/Library/Group Containers/keys/agent.sock")
    }

    @Test func fallsBackToTheEnvironment() {
        #expect(SSHAgentSocket.path(fromSSHConfig: "host mini\nforwardagent no\n", environment: environment) == "/tmp/launchd/Listeners")
        #expect(SSHAgentSocket.path(fromSSHConfig: "identityagent SSH_AUTH_SOCK\n", environment: environment) == "/tmp/launchd/Listeners")
        #expect(SSHAgentSocket.path(fromSSHConfig: "", environment: environment) == "/tmp/launchd/Listeners")
    }

    @Test func readsAVariableTheConfigNames() {
        #expect(SSHAgentSocket.path(fromSSHConfig: "identityagent $OTHER\n", environment: environment) == "/tmp/other.sock")
        #expect(SSHAgentSocket.path(fromSSHConfig: "identityagent ${OTHER}\n", environment: environment) == "/tmp/other.sock")
        #expect(SSHAgentSocket.path(fromSSHConfig: "identityagent $MISSING\n", environment: environment) == nil)
    }

    @Test func lendsNothingWithoutAnAgent() {
        #expect(SSHAgentSocket.path(fromSSHConfig: "identityagent none\n", environment: environment) == nil)
        #expect(SSHAgentSocket.path(fromSSHConfig: "forwardagent no\n", environment: [:]) == nil)
        #expect(SSHAgentSocket.path(fromSSHConfig: "", environment: ["SSH_AUTH_SOCK": ""]) == nil)
    }

    /// The frames go both ways under their own message, apart from previews'.
    @Test func framesSurviveTheWire() throws {
        let frame = TunnelFrame.data(id: 3, bytes: Data([0, 0, 0, 1, 11]))
        let up = try CompanionCoding.encoder.encode(ClientMessage.sshAgent(frame))
        guard case .sshAgent(let fromClient) = try CompanionCoding.decoder.decode(ClientMessage.self, from: up) else {
            Issue.record("not an sshAgent message")
            return
        }
        #expect(fromClient == frame)
        let down = try CompanionCoding.encoder.encode(ServerMessage.sshAgent(frame))
        guard case .sshAgent(let fromServer) = try CompanionCoding.decoder.decode(ServerMessage.self, from: down) else {
            Issue.record("not an sshAgent message")
            return
        }
        #expect(fromServer == frame)
    }
}
