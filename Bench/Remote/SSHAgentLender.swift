import BenchKit
import Foundation

/// This Mac's end of lending its SSH agent to a paired Mac (see
/// SSHAgentForwarding in BenchKit): each stream that Mac opens is connected
/// to the agent ssh would use here, so whatever guards the keys on this
/// Mac still asks before they're used.
///
/// Made only for a Mac you've turned Forward SSH Agent on for.
final class SSHAgentLender {
    private var mux = TunnelMux()
    private var sockets: [UInt32: UnixSocketStream] = [:]
    private let send: (TunnelFrame) -> Void
    /// The agent's socket, once it's been looked up. Nil after that means
    /// this Mac has none.
    private var agent: String?
    private var hasLooked = false
    /// Streams opened before then, with what they've been sent so far.
    private var early: [UInt32: [Data]] = [:]

    /// `send` puts a frame on the paired Mac's connection. `findAgent`
    /// answers with the agent's socket, off the main thread.
    init(findAgent: @escaping @Sendable () -> String?, send: @escaping (TunnelFrame) -> Void) {
        self.send = send
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let path = findAgent()
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.found(path) }
            }
        }
    }

    /// Lends the agent ssh would use to log in to `host`.
    convenience init(host: String, send: @escaping (TunnelFrame) -> Void) {
        self.init(findAgent: { Self.agentSocket(forHost: host) }, send: send)
    }

    var streamCount: Int { sockets.count }

    /// A frame from the paired Mac.
    func receive(_ frame: TunnelFrame) {
        // Only the other side opens streams.
        if case .opened = frame { return }
        for event in mux.receive(frame) {
            switch event {
            case .open(let id, _):
                if hasLooked { connect(id) } else { early[id] = [] }
            case .data(let id, let bytes):
                if early[id] != nil { early[id]?.append(bytes) } else { write(bytes, to: id) }
            case .closed(let id, _):
                early[id] = nil
                sockets.removeValue(forKey: id)?.close()
            case .connected:
                break
            }
        }
        pump()
    }

    /// The paired Mac went away: every stream is over.
    func reset() {
        _ = mux.reset()
        early = [:]
        for socket in sockets.values { socket.close() }
        sockets = [:]
    }

    private func found(_ path: String?) {
        agent = path
        hasLooked = true
        let waiting = early
        early = [:]
        for (id, sent) in waiting {
            connect(id)
            for bytes in sent { write(bytes, to: id) }
        }
        pump()
    }

    private func write(_ bytes: Data, to id: UInt32) {
        let count = bytes.count
        sockets[id]?.write(bytes) { [weak self] in
            self?.mux.consumed(count, on: id)
            self?.pump()
        }
    }

    private func connect(_ id: UInt32) {
        guard let path = agent else {
            mux.refuse(id, problem: "There's no SSH agent on the Mac lending one.")
            return
        }
        guard let socket = UnixSocketStream(connectingTo: path) else {
            mux.refuse(id, problem: "The SSH agent on the Mac lending one isn't answering.")
            return
        }
        sockets[id] = socket
        socket.onData = { [weak self] bytes in
            self?.mux.send(bytes, on: id)
            self?.pump()
        }
        socket.onEnd = { [weak self] in
            guard let self else { return }
            self.sockets[id] = nil
            self.mux.close(id)
            self.pump()
        }
        mux.accept(id)
        socket.start()
    }

    private func pump() {
        while true {
            let frames = mux.nextFrames()
            if frames.isEmpty { break }
            frames.forEach(send)
        }
    }

    /// The agent `ssh <host>` would use on this Mac: the `IdentityAgent`
    /// its config gives that host, or else this Mac's own agent. Asks ssh,
    /// so `Host` and `Match` blocks count as they do for a real login.
    nonisolated static func agentSocket(forHost host: String) -> String? {
        var environment = ProcessInfo.processInfo.environment
        // Not the proxy socket this Mac may itself be borrowing through:
        // two Macs lending to each other would go round for ever.
        environment["SSH_AUTH_SOCK"] = SSHAgentProxy.ownAgent
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = ["-G", "--", host]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        var printed = ""
        if (try? process.run()) != nil {
            printed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
        }
        return SSHAgentSocket.path(fromSSHConfig: printed, environment: environment)
    }
}
