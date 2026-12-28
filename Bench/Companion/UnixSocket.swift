import Darwin
import Foundation

/// A Unix socket's path as the address the socket calls take.
nonisolated enum UnixSocketAddress {
    /// Calls `body` (bind or connect) with the address for `path`. Fails
    /// like the call would when the path is too long for one.
    static func with(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            errno = ENAMETOOLONG
            return -1
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
}

/// One connection on a Unix socket, read and written on the main queue.
/// Whoever holds one must `close()` it when done.
final class UnixSocketStream {
    private let io: DispatchIO
    private var isClosed = false
    /// Writes not yet on the socket. A close waits for them.
    private var writing = 0
    /// Bytes from the other end.
    var onData: ((Data) -> Void)?
    /// The other end hung up, or the socket failed. Not called after `close()`.
    var onEnd: (() -> Void)?

    /// Takes over a connected socket, and closes it in the end.
    init(descriptor: Int32) {
        var on: Int32 = 1
        // Writing to a socket whose other end has gone must fail, not end the app.
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        io = DispatchIO(type: .stream, fileDescriptor: descriptor, queue: .main) { _ in Darwin.close(descriptor) }
        // Hand over what's there as it comes, not once a buffer fills.
        io.setLimit(lowWater: 1)
    }

    /// Connects to the socket at `path`, or nil when nothing answers there.
    convenience init?(connectingTo path: String) {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        // Not blocking, so a listener that has stopped accepting can't hold
        // the main thread: the connect fails instead.
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) != -1,
              UnixSocketAddress.with(path, { connect(descriptor, $0, $1) }) == 0 else {
            Darwin.close(descriptor)
            return nil
        }
        self.init(descriptor: descriptor)
    }

    /// Starts reading. Set `onData` and `onEnd` first.
    func start() {
        io.read(offset: 0, length: .max, queue: .main) { [weak self] done, data, _ in
            let bytes = data.map { Data($0) } ?? Data()
            MainActor.assumeIsolated {
                guard let self, !self.isClosed else { return }
                if !bytes.isEmpty { self.onData?(bytes) }
                if done { self.end() }
            }
        }
    }

    /// `done` runs once the bytes are on the socket, and not if it closed first.
    func write(_ data: Data, done: (@MainActor () -> Void)? = nil) {
        guard !isClosed, !data.isEmpty else { return }
        writing += 1
        let bytes = data.withUnsafeBytes { DispatchData(bytes: $0) }
        io.write(offset: 0, data: bytes, queue: .main) { [weak self] finished, _, error in
            guard finished else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                self.writing -= 1
                if self.isClosed {
                    if self.writing == 0 { self.io.close(flags: .stop) }
                } else if error != 0 {
                    self.end()
                } else {
                    done?()
                }
            }
        }
    }

    /// Hangs up, once what's already been written has gone.
    func close() {
        guard !isClosed else { return }
        isClosed = true
        if writing == 0 { io.close(flags: .stop) }
    }

    private func end() {
        guard !isClosed else { return }
        isClosed = true
        io.close(flags: .stop)
        onEnd?()
    }
}

/// Listens on a Unix socket only this user can connect to, and hands over
/// each connection on the main queue.
final class UnixSocketListener {
    let path: String
    private let source: DispatchSourceRead

    /// Nil when the socket can't be made at `path`. Anything already there
    /// is replaced.
    init?(path: String, onConnection: @escaping @MainActor (UnixSocketStream) -> Void) {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return nil }
        unlink(path)
        guard UnixSocketAddress.with(path, { bind(descriptor, $0, $1) }) == 0,
              chmod(path, 0o600) == 0,
              fcntl(descriptor, F_SETFL, O_NONBLOCK) != -1,
              listen(descriptor, 16) == 0 else {
            NSLog("Workbench: couldn't listen on \(path): \(String(cString: strerror(errno)))")
            Darwin.close(descriptor)
            return nil
        }
        self.path = path
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .main)
        source.setEventHandler {
            MainActor.assumeIsolated {
                while true {
                    let connection = Darwin.accept(descriptor, nil, nil)
                    guard connection >= 0 else { break }
                    onConnection(UnixSocketStream(descriptor: connection))
                }
            }
        }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.resume()
    }

    /// Stops listening and removes the socket. Connections already made carry on.
    func stop() {
        source.cancel()
        unlink(path)
    }
}
