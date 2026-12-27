import BenchKit
import Darwin
import Foundation
import Observation

/// The socket this Mac's tabs and git find as `SSH_AUTH_SOCK` while it
/// borrows a paired Mac's SSH agent (see SSHAgentForwarding in BenchKit).
///
/// Each program that connects is passed to the paired Mac that's lending
/// its agent right now. With none connected, it's passed to this Mac's own
/// agent, so ssh works as it did before whenever nobody is lending.
///
/// Off unless turned on, in Settings > Remote Access. While it's on, every
/// tab opened from then on, and everything Workbench runs itself, uses the
/// socket: the variable is set in Workbench's own environment, which they
/// all start from.
@Observable
final class SSHAgentProxy {
    static let shared = SSHAgentProxy(path: BenchPaths.support.appendingPathComponent("ssh-agent.sock").path, setsEnvironment: true)
    static let enabledKey = "companion.sshAgent"

    /// This Mac's own agent: what `SSH_AUTH_SOCK` was when Workbench
    /// started, before this changed it.
    nonisolated static let ownAgent: String? = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"].flatMap { $0.isEmpty ? nil : $0 }

    /// Listening, with `SSH_AUTH_SOCK` pointing here.
    private(set) var isRunning = false
    /// The paired Mac to pass a new connection to, if one is lending.
    @ObservationIgnored var lender: (() -> BorrowedSSHAgent?)?

    @ObservationIgnored let path: String
    @ObservationIgnored private let setsEnvironment: Bool
    @ObservationIgnored private let fallback: String?
    @ObservationIgnored private var listener: UnixSocketListener?
    /// Connections passed to this Mac's own agent, each with its other half.
    @ObservationIgnored private var pipes: [ObjectIdentifier: (UnixSocketStream, UnixSocketStream)] = [:]

    /// `fallback` is the agent used while nobody is lending. Only the
    /// shared one changes Workbench's environment.
    init(path: String, setsEnvironment: Bool = false, fallback: String? = SSHAgentProxy.ownAgent) {
        self.path = path
        self.setsEnvironment = setsEnvironment
        self.fallback = fallback
    }

    /// Whether this Mac borrows paired Macs' agents. Saved.
    var isEnabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }

    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        if on { start() } else { stop() }
    }

    /// Call at launch, before any tab opens, so they all get the socket.
    func startIfEnabled() {
        if isEnabled { start() }
    }

    func start() {
        guard listener == nil else { return }
        // Read before the variable changes.
        _ = Self.ownAgent
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        guard let listener = UnixSocketListener(path: path, onConnection: { [weak self] in self?.accept($0) }) else { return }
        self.listener = listener
        if setsEnvironment { setenv("SSH_AUTH_SOCK", path, 1) }
        isRunning = true
    }

    func stop() {
        guard let listener else { return }
        listener.stop()
        self.listener = nil
        if setsEnvironment {
            if let own = Self.ownAgent { setenv("SSH_AUTH_SOCK", own, 1) } else { unsetenv("SSH_AUTH_SOCK") }
        }
        for (a, b) in pipes.values {
            a.close()
            b.close()
        }
        pipes = [:]
        isRunning = false
    }

    private func accept(_ stream: UnixSocketStream) {
        if let lender = lender?() {
            lender.adopt(stream)
            return
        }
        guard let fallback, let agent = UnixSocketStream(connectingTo: fallback) else {
            stream.close()
            return
        }
        let id = ObjectIdentifier(stream)
        pipes[id] = (stream, agent)
        let hangUp: () -> Void = { [weak self] in
            guard let (a, b) = self?.pipes.removeValue(forKey: id) else { return }
            a.close()
            b.close()
        }
        stream.onData = { [weak agent] in agent?.write($0) }
        agent.onData = { [weak stream] in stream?.write($0) }
        stream.onEnd = hangUp
        agent.onEnd = hangUp
        stream.start()
        agent.start()
    }
}

/// The borrowing Mac's end of one paired Mac's lent agent: each program
/// that connects to the proxy socket becomes a stream to that Mac.
final class BorrowedSSHAgent {
    /// How long the lending Mac's agent gets to answer. Someone may have
    /// to approve the key there, but nobody is going to after this long,
    /// and the git or ssh that asked shouldn't wait for good.
    static let answerTimeout: TimeInterval = 120

    private var mux = TunnelMux()
    private var sockets: [UInt32: UnixSocketStream] = [:]
    /// Streams with a request out and no answer yet, and what ends them.
    private var waiting: [UInt32: DispatchWorkItem] = [:]
    private let send: (TunnelFrame) -> Void
    private let answerTimeout: TimeInterval

    /// `send` puts a frame on the lending Mac's connection.
    init(answerTimeout: TimeInterval = BorrowedSSHAgent.answerTimeout, send: @escaping (TunnelFrame) -> Void) {
        self.answerTimeout = answerTimeout
        self.send = send
    }

    var streamCount: Int { sockets.count }

    /// A program connected to the proxy socket: carry it to the lender.
    func adopt(_ stream: UnixSocketStream) {
        let id = mux.open(port: 0)
        sockets[id] = stream
        stream.onData = { [weak self] bytes in
            guard let self else { return }
            self.mux.send(bytes, on: id)
            self.expectAnswer(on: id)
            self.pump()
        }
        stream.onEnd = { [weak self] in
            guard let self else { return }
            self.forget(id)
            self.mux.close(id)
            self.pump()
        }
        stream.start()
        pump()
    }

    /// A frame from the lending Mac.
    func receive(_ frame: TunnelFrame) {
        // Only this side opens streams.
        if case .open = frame { return }
        for event in mux.receive(frame) {
            switch event {
            case .data(let id, let bytes):
                waiting.removeValue(forKey: id)?.cancel()
                let count = bytes.count
                sockets[id]?.write(bytes) { [weak self] in
                    self?.mux.consumed(count, on: id)
                    self?.pump()
                }
            case .closed(let id, _):
                forget(id)?.close()
            case .open, .connected:
                break
            }
        }
        pump()
    }

    /// The lending Mac went away: every stream is over.
    func reset() {
        _ = mux.reset()
        for id in Array(sockets.keys) { forget(id)?.close() }
    }

    @discardableResult
    private func forget(_ id: UInt32) -> UnixSocketStream? {
        waiting.removeValue(forKey: id)?.cancel()
        return sockets.removeValue(forKey: id)
    }

    private func expectAnswer(on id: UInt32) {
        guard waiting[id] == nil else { return }
        let giveUp = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.sockets[id] != nil else { return }
                NSLog("Workbench: the paired Mac's SSH agent didn't answer in \(Int(self.answerTimeout)) seconds")
                self.forget(id)?.close()
                self.mux.close(id, problem: "No answer in time.")
                self.pump()
            }
        }
        waiting[id] = giveUp
        DispatchQueue.main.asyncAfter(deadline: .now() + answerTimeout, execute: giveUp)
    }

    private func pump() {
        while true {
            let frames = mux.nextFrames()
            if frames.isEmpty { break }
            frames.forEach(send)
        }
    }
}
