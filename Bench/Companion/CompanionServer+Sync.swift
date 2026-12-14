import BenchKit
import CryptoKit
import Foundation

// The Mac's side of the new app: the device handshake, and the sync
// protocol (positions, patches, live state, conversations by message id,
// commands with receipts). See docs/sync-protocol.md.

extension CompanionServer {
    // MARK: Device handshake

    func handleDevice(_ message: DeviceClientMessage, from client: Client) {
        if throttle.isBlocked(client.address, at: .now) {
            remove(client)
            return
        }
        switch message {
        case .hello(let hello):
            guard client.handshake == nil else { return reject(client, "Say hello once.") }
            do {
                let handshake = try DeviceHandshake.Mac(hello: hello, macKey: deviceKey)
                client.handshake = handshake
                send(.device(.challenge(handshake.challenge)), to: client)
            } catch {
                reject(client, "That isn't a hello this Mac can read.")
            }
        case .proof(let proof):
            guard let handshake = client.handshake else { return reject(client, "Say hello first.") }
            client.handshake = nil
            do {
                let (channel, outcome) = try handshake.finish(proof: proof) { [devices] in devices.publicKey(of: $0) }
                let id: String, name: String
                switch outcome {
                case .known(let device):
                    id = device
                    name = devices.name(of: device) ?? "iPhone"
                    devices.seen(device)
                case .enrolling(let device, let publicKey, let deviceName, let code):
                    // A one-time code from the QR code, or the old pairing
                    // token from a phone that's moving over to its own key.
                    guard offers.redeem(code) || constantTimeEquals(code, token()) else { throw DeviceHandshakeError.badCode }
                    id = device
                    name = deviceName
                    devices.add(id: device, name: deviceName, publicKey: publicKey)
                    onDeviceAdded?(deviceName)
                    #if DEBUG
                    writeTestEnrollment()
                    #endif
                }
                // From here on, everything both ways is sealed.
                client.channel = channel
                client.pairedDevice = id
                client.device = name
                updateDevices()
                welcome(client)
                send(.access(DeviceAccess(device: id, macName: Host.current().localizedName ?? "Mac",
                                          relay: relayEndpoint?(), relaySecret: relayEndpoint?() == nil ? nil : token())), to: client)
            } catch let error as DeviceHandshakeError {
                throttle.failed(from: client.address, at: .now)
                switch error {
                case .unknownDevice: reject(client, "This Mac doesn't know this device any more. Pair it again in Workbench's settings.")
                case .badCode: reject(client, "That pairing code has expired or was already used. Scan the code on your Mac again.")
                default: reject(client, "The pairing didn't check out. Scan the code on your Mac again.")
                }
            } catch {
                throttle.failed(from: client.address, at: .now)
                reject(client, "The pairing didn't check out.")
            }
        }
    }

    private func reject(_ client: Client, _ reason: String) {
        send(.device(.rejected(reason)), to: client)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak client] in
            MainActor.assumeIsolated { if let client { self?.remove(client) } }
        }
    }

    /// Takes a device off the list and closes its connections.
    func removeDevice(_ id: String) {
        devices.remove(id)
        for client in clients.values where client.pairedDevice == id { remove(client) }
    }

    // MARK: Sync

    func handleSync(_ message: SyncClientMessage, from client: Client) {
        switch message {
        case .subscribeHost(let since):
            // Bring the history up to date first, so the catch-up is current.
            let snapshot = snapshots.build()
            lastSnapshot = snapshot
            syncTick(snapshot, except: client)
            switch journal.catchUp(from: since) {
            case .current:
                break
            case .patches(let missed):
                for (position, patch) in missed { send(.sync(.hostPatch(position: position, patch: patch)), to: client) }
            case .reset(let position, let snapshot, let live):
                send(.sync(.hostReset(position: position, snapshot: snapshot, live: live)), to: client)
                return
            }
            // Live state isn't in the history, so a client that caught up
            // by patches gets the whole of it now.
            send(.sync(.live(journal.live)), to: client)
        case .subscribeChat(let tabID, let after):
            client.watching.insert(tabID)
            if client.features.contains(CompanionFeature.sideQuestions), let question = SideQuestions.shared.byTab[tabID] {
                send(.sideQuestion(sessionID: tabID, question: question), to: client)
            }
            guard let path = snapshots.transcriptPath(tabID: tabID) else {
                send(.sync(.chatReset(sessionID: tabID, messages: [], hasMore: false)), to: client)
                return
            }
            watchTranscriptFile(tabID: tabID, path: path)
            transcripts.opening(tabID: tabID, path: path) { [weak self, weak client] messages, hasMore in
                guard let self, let client else { return }
                // Resume from the client's last message when it's in the
                // latest page; otherwise start the client over.
                if let after, let index = messages.lastIndex(where: { $0.id == after }) {
                    sendChat(sessionID: tabID, messages: Array(messages[(index + 1)...]), kind: .append, hasMore: false, to: client,
                             always: true)
                } else {
                    sendChat(sessionID: tabID, messages: messages, kind: .reset, hasMore: hasMore, to: client)
                }
            }
        case .unsubscribeChat(let tabID):
            client.watching.remove(tabID)
            transcripts.forget(except: watchedTabs)
            dropUnwatchedTranscriptWatches()
        case .earlierChat(let tabID, let before):
            guard client.watching.contains(tabID), let path = snapshots.transcriptPath(tabID: tabID) else { return }
            transcripts.earlier(tabID: tabID, path: path, before: before, count: Self.pageSize) { [weak self, weak client] messages, hasMore in
                guard let self, let client else { return }
                sendChat(sessionID: tabID, messages: messages, kind: .earlier, hasMore: hasMore, to: client)
            }
        case .command(let command):
            perform(command, from: client)
        case .watchArtifacts(let projectID):
            client.artifacts[projectID] = []
            sendArtifacts(projectID, to: client)
        case .unwatchArtifacts(let projectID):
            client.artifacts[projectID] = nil
        case .watchDay(let daysBack):
            client.day = min(max(daysBack, 0), 7)
            client.lastDay = nil
            sendDay(to: client)
        case .unwatchDay:
            client.day = nil
            client.lastDay = nil
        case .devices:
            send(.sync(.devices(devices.devices, current: client.pairedDevice)), to: client)
        }
    }

    /// Feeds the history a new snapshot and sends sync clients what changed.
    func syncTick(_ snapshot: ProjectsSnapshot, except skipped: Client? = nil) {
        let update = journal.update(snapshot)
        let subscribers = clients.values.filter { $0.isAuthorized && $0.syncs && $0 !== skipped }
        guard !subscribers.isEmpty else { return }
        if let (position, patch) = update.patch {
            for client in subscribers { send(.sync(.hostPatch(position: position, patch: patch)), to: client) }
        }
        if !update.live.isEmpty {
            for client in subscribers { send(.sync(.live(update.live)), to: client) }
        }
    }

    // MARK: Commands

    /// Applies a command once. A command seen before gets its first receipt
    /// again, and nothing else happens.
    func perform(_ command: SyncCommand, from client: Client) {
        if let receipt = ledger.receipt(for: command.id) {
            send(.sync(.receipt(receipt)), to: client)
            return
        }
        func finish(_ problem: String?, refused: Bool = true, project: UUID? = nil, session: UUID? = nil) {
            let receipt = SyncReceipt(id: command.id, outcome: problem == nil ? .applied : (refused ? .refused : .stale),
                                      problem: problem, projectID: project, sessionID: session)
            ledger.record(receipt)
            send(.sync(.receipt(receipt)), to: client)
        }
        func settleSoon() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                MainActor.assumeIsolated { self?.tick() }
            }
        }
        switch command.body {
        case .answer(let tabID, let requestID, let allow):
            guard currentRequest(of: tabID) == requestID else {
                return finish("This request changed before your answer got there.", refused: false)
            }
            finish(snapshots.answer(allow: allow, tabID: tabID))
            settleSoon()
        case .answerQuestions(let tabID, let requestID, let answers):
            guard currentRequest(of: tabID) == requestID else {
                return finish("These questions changed before your answer got there.", refused: false)
            }
            finish(snapshots.answer(answers, tabID: tabID))
            settleSoon()
        case .message(let message):
            switch message {
            case .reply(let tabID, let text):
                finish(snapshots.reply(text, tabID: tabID))
            case .replyWithAttachments(let tabID, let text, let attachments):
                finish(snapshots.reply(text, attachments: attachments, tabID: tabID))
            case .interrupt(let tabID):
                finish(snapshots.interrupt(tabID: tabID))
                settleSoon()
            case .sendQueueNow(let tabID):
                finish(snapshots.sendQueueNow(tabID: tabID))
                settleSoon()
            case .answer, .answerQuestions:
                // Only with the request they're for (above).
                finish("Answers need the request they're for.")
            case .newClaudeTab(let projectID, let prompt):
                if let tab = snapshots.newClaudeTab(projectID: projectID, prompt: prompt) {
                    finish(nil, project: projectID, session: tab)
                    tick()
                } else {
                    finish("Couldn't open a tab. Is the project still in Workbench?")
                }
            case .resumeSession(let projectID, let sessionID):
                if let tab = snapshots.resume(projectID: projectID, sessionID: sessionID) {
                    finish(nil, project: projectID, session: tab)
                    tick()
                } else {
                    finish("Couldn't open that session. Is the project still in Workbench?")
                }
            case .newAgent(let parentID, let prompt, let branch, let base, let ticket):
                let ticket = LinearAccount.shared.isConnected ? ticket.flatMap(LinearIssue.identifier(from:)) : nil
                Task { [weak self, weak client] in
                    guard let self else { return }
                    do {
                        guard let started = try await snapshots.newAgent(parentID: parentID, prompt: prompt, branch: branch, base: base, ticket: ticket) else {
                            if client != nil { finish("Couldn't start the agent. Is the project still in Workbench?") }
                            return
                        }
                        finish(nil, project: started.project, session: started.tab)
                        tick()
                    } catch {
                        finish(error.localizedDescription)
                    }
                }
            case .hello, .device, .sync, .ping, .features:
                finish("That can't be sent as a command.")
            default:
                // Everything else answers the way it always has; the
                // receipt says the Mac took it.
                handle(message, from: client)
                finish(nil)
            }
        }
    }

    /// The request a session is showing right now, as the phone names it.
    private func currentRequest(of tabID: UUID) -> String? {
        let snapshot = snapshots.build()
        return snapshot.projects.lazy.flatMap(\.sessions).first { $0.id == tabID }?.requestID
    }

    // MARK: Conversations

    enum ChatKind { case reset, append, earlier }

    /// Sends a sync client part of a conversation: pictures as previews,
    /// the newest messages that fit when a frame would be too big.
    func sendChat(sessionID: UUID, messages: [TranscriptMessage], kind: ChatKind, hasMore: Bool, to client: Client,
                  always: Bool = false) {
        var fitted = client.fitted(messages)
        var hasMore = hasMore
        if kind == .reset, fitted.count > Self.pageSize {
            fitted = Array(fitted.suffix(Self.pageSize))
            hasMore = true
        }
        guard kind != .append || always || !fitted.isEmpty else { return }
        client.enqueueTranscript { [weak self, weak client] in
            let shrunk = await ImagePreviews.shared.shrink(fitted)
            guard let self, let client, client.watching.contains(sessionID) else { return }
            var kept = shrunk, more = hasMore
            while true {
                let message: SyncServerMessage = switch kind {
                case .reset: .chatReset(sessionID: sessionID, messages: kept, hasMore: more)
                case .append: .chatAppend(sessionID: sessionID, messages: kept)
                case .earlier: .chatEarlier(sessionID: sessionID, messages: kept, hasMore: more)
                }
                guard let data = try? CompanionCoding.encoder.encode(ServerMessage.sync(message)) else { return }
                if data.count <= Self.frameBudget || kept.count <= 1 {
                    send(data: data, to: client)
                    return
                }
                kept.removeFirst(kept.count / 2)
                more = true
            }
        }
    }

    /// Starts watching a conversation's file, so what's written goes out
    /// at once.
    func watchTranscriptFile(tabID: UUID, path: String) {
        if let watch = transcriptWatches[tabID], watch.path == path { return }
        transcriptWatches[tabID] = TranscriptFileWatch(path: path) { [weak self] in
            self?.pollChat(tabID)
        }
    }

    func dropUnwatchedTranscriptWatches() {
        let watched = watchedTabs
        for id in transcriptWatches.keys where !watched.contains(id) { transcriptWatches[id] = nil }
    }

    private func pollChat(_ tabID: UUID) {
        guard let path = snapshots.transcriptPath(tabID: tabID) else { return }
        transcripts.poll(tabID: tabID, path: path) { [weak self] messages, replaces in
            guard let self else { return }
            for client in clients.values where client.watching.contains(tabID) {
                sendTranscript(sessionID: tabID, messages: messages, replaces: replaces, to: client)
            }
        }
    }

    // MARK: Artifacts and the day

    /// Reads what sync clients watch again, every ten seconds, and sends
    /// what changed. The phone never has to ask again.
    func syncExtrasTick() {
        guard Date.now.timeIntervalSince(extrasRead) >= 10 else { return }
        let watchers = clients.values.filter { $0.syncs && (!$0.artifacts.isEmpty || $0.day != nil) }
        guard !watchers.isEmpty else { return }
        extrasRead = .now
        for client in watchers {
            for projectID in client.artifacts.keys { sendArtifacts(projectID, to: client) }
            sendDay(to: client)
        }
    }

    private func sendArtifacts(_ projectID: UUID, to client: Client) {
        guard let path = snapshots.projectPath(projectID) else { return }
        Task { [weak self, weak client] in
            let links = await ArtifactLibrary.shared.load(path: path)
            guard let self, let client, let last = client.artifacts[projectID], last != links || last.isEmpty else { return }
            client.artifacts[projectID] = links
            send(.sync(.artifacts(projectID: projectID, links: links)), to: client)
        }
    }

    private func sendDay(to client: Client) {
        guard let daysBack = client.day else { return }
        Task { [weak self, weak client] in
            guard let self else { return }
            let day = await DayActivity.shared.companionDay(daysBack: daysBack, store: snapshots.store, terminals: snapshots.terminals)
            guard let client, client.day == daysBack, client.lastDay != day else { return }
            client.lastDay = day
            send(.sync(.day(daysBack: daysBack, day: day)), to: client)
        }
    }
}

/// Calls back, on the main actor, when a file is written to, at most four
/// times a second. A file that's replaced (rotated, rewritten) is watched
/// again at its path.
final class TranscriptFileWatch {
    let path: String
    private var source: DispatchSourceFileSystemObject?
    private let changed: @MainActor () -> Void
    private var pending = false

    init(path: String, changed: @escaping @MainActor () -> Void) {
        self.path = path
        self.changed = changed
        open()
    }

    private func open() {
        let descriptor = Darwin.open(path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .extend, .delete, .rename],
                                                               queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let source = self.source else { return }
                if source.data.contains(.delete) || source.data.contains(.rename) {
                    source.cancel()
                    self.source = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                        MainActor.assumeIsolated { self?.open() }
                    }
                }
                self.fire()
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        self.source = source
    }

    private func fire() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pending = false
                self.changed()
            }
        }
    }

    deinit { source?.cancel() }
}

#if DEBUG
extension CompanionServer {
    /// A test copy (BENCH_TEST_COMPANION_PORT) writes a pairing link for the
    /// new app into its support folder, with a fresh code after each use, so
    /// tests can pair without the Settings window.
    func writeTestEnrollment() {
        guard let port = ProcessInfo.processInfo.environment["BENCH_TEST_COMPANION_PORT"] else { return }
        let key = DeviceKeys.fingerprint(deviceKey.publicKey.x963Representation)
        var parts = URLComponents()
        parts.scheme = "bench"
        parts.host = "enroll"
        parts.queryItems = [URLQueryItem(name: "host", value: "ws://127.0.0.1:\(port)"), URLQueryItem(name: "key", value: key),
                            URLQueryItem(name: "code", value: offers.current()),
                            URLQueryItem(name: "name", value: "Test Mac")]
        try? parts.url?.absoluteString.write(to: support.appending(path: "test-enroll-url"), atomically: true, encoding: .utf8)
    }
}
#endif
