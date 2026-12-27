import BenchKit
import Foundation
import Testing
@testable import Bench

/// A program on the borrowing Mac talks to the lending Mac's agent through
/// the proxy socket, and to its own Mac's agent when nobody is lending.
@MainActor
struct SSHAgentForwardingTests {
    /// Short, since a socket's path has to fit in about 100 bytes.
    private func socketPath() -> String { "/tmp/bench-agent-\(UUID().uuidString.prefix(8)).sock" }

    private func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
        #expect(condition(), "\(what) didn't happen in time")
    }

    /// Stands in for an agent: answers what it's sent with `name` in front,
    /// or says nothing at all.
    private final class FakeAgent {
        let path: String
        private var listener: UnixSocketListener?
        private var streams: [UnixSocketStream] = []

        init(path: String, name: String, answers: Bool = true) {
            self.path = path
            listener = UnixSocketListener(path: path) { [weak self] stream in
                self?.streams.append(stream)
                stream.onData = { [weak stream] in
                    if answers { stream?.write(Data(name.utf8) + $0) }
                }
                stream.start()
            }
        }

        func stop() {
            listener?.stop()
            streams.forEach { $0.close() }
        }
    }

    /// A program using the proxy socket, as ssh would.
    private final class Program {
        let stream: UnixSocketStream
        var heard = ""
        var ended = false

        init?(path: String) {
            guard let stream = UnixSocketStream(connectingTo: path) else { return nil }
            self.stream = stream
            stream.onData = { [weak self] in self?.heard += String(decoding: $0, as: UTF8.self) }
            stream.onEnd = { [weak self] in self?.ended = true }
            stream.start()
        }
    }

    /// The two Macs' ends, with frames crossing a turn of the main queue
    /// later, in order, as they would over a connection.
    private final class Pair {
        var borrowed: BorrowedSSHAgent!
        var lender: SSHAgentLender!

        init(agent: String?, answerTimeout: TimeInterval = 5) {
            borrowed = BorrowedSSHAgent(answerTimeout: answerTimeout) { [weak self] frame in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.lender.receive(frame) } }
            }
            lender = SSHAgentLender(findAgent: { agent }) { [weak self] frame in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.borrowed.receive(frame) } }
            }
        }
    }

    @Test func aProgramReachesTheLendingMacsAgent() async throws {
        let lent = FakeAgent(path: socketPath(), name: "lent:")
        let own = FakeAgent(path: socketPath(), name: "own:")
        let pair = Pair(agent: lent.path)
        let proxy = SSHAgentProxy(path: socketPath(), fallback: own.path)
        proxy.lender = { pair.borrowed }
        proxy.start()
        defer {
            proxy.stop()
            lent.stop()
            own.stop()
        }
        #expect(proxy.isRunning)

        // Sent at once, before the lender has found its agent.
        let program = try #require(Program(path: socketPath(of: proxy)))
        program.stream.write(Data("sign".utf8))
        try await until("the lent agent answering") { program.heard == "lent:sign" }
        program.stream.write(Data("again".utf8))
        try await until("it answering again") { program.heard == "lent:signlent:again" }

        program.stream.close()
        try await until("both ends letting go") { pair.borrowed.streamCount == 0 && pair.lender.streamCount == 0 }
    }

    @Test func aProgramGetsThisMacsAgentWhenNobodyLends() async throws {
        let own = FakeAgent(path: socketPath(), name: "own:")
        let proxy = SSHAgentProxy(path: socketPath(), fallback: own.path)
        proxy.start()
        defer {
            proxy.stop()
            own.stop()
        }
        let program = try #require(Program(path: socketPath(of: proxy)))
        program.stream.write(Data("sign".utf8))
        try await until("this Mac's agent answering") { program.heard == "own:sign" }
    }

    @Test func theLenderGoingAwayHangsUp() async throws {
        let lent = FakeAgent(path: socketPath(), name: "lent:")
        let pair = Pair(agent: lent.path)
        let proxy = SSHAgentProxy(path: socketPath(), fallback: nil)
        proxy.lender = { pair.borrowed }
        proxy.start()
        defer {
            proxy.stop()
            lent.stop()
        }
        let program = try #require(Program(path: socketPath(of: proxy)))
        program.stream.write(Data("sign".utf8))
        try await until("the lent agent answering") { program.heard == "lent:sign" }
        pair.borrowed.reset()
        pair.lender.reset()
        try await until("the program being hung up on") { program.ended }
        #expect(pair.lender.streamCount == 0)
    }

    @Test func aMacWithNoAgentRefuses() async throws {
        let pair = Pair(agent: nil)
        let proxy = SSHAgentProxy(path: socketPath(), fallback: nil)
        proxy.lender = { pair.borrowed }
        proxy.start()
        defer { proxy.stop() }
        let program = try #require(Program(path: socketPath(of: proxy)))
        try await until("the program being hung up on") { program.ended }
        #expect(pair.borrowed.streamCount == 0)
    }

    /// Nobody approved the key on the lending Mac: the program isn't left waiting.
    @Test func anAgentThatNeverAnswersIsGivenUpOn() async throws {
        let silent = FakeAgent(path: socketPath(), name: "", answers: false)
        let pair = Pair(agent: silent.path, answerTimeout: 0.2)
        let proxy = SSHAgentProxy(path: socketPath(), fallback: nil)
        proxy.lender = { pair.borrowed }
        proxy.start()
        defer {
            proxy.stop()
            silent.stop()
        }
        let program = try #require(Program(path: socketPath(of: proxy)))
        program.stream.write(Data("sign".utf8))
        try await until("the program being hung up on") { program.ended }
        try await until("the lender letting go") { pair.lender.streamCount == 0 }
    }

    private func socketPath(of proxy: SSHAgentProxy) -> String { proxy.path }
}
