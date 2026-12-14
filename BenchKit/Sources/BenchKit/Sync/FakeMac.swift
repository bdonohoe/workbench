import Foundation

/// A Mac in memory that speaks the sync protocol by the same rules as the
/// real one (CompanionServer+Sync.swift): a numbered history, live state
/// apart, conversations by message id, receipts kept by command id. It
/// drives the sync tests, and the new app's demo.
public final class FakeMac {
    /// What's true on this Mac right now, live state included.
    public private(set) var snapshot: ProjectsSnapshot
    public private(set) var transcripts: [UUID: [TranscriptMessage]]
    public private(set) var journal: HostJournal
    /// Receipts by command id.
    public private(set) var ledger: [String: SyncReceipt] = [:]
    /// Each command id applied, in order. A command applied twice would
    /// show up twice.
    public private(set) var applied: [String] = []
    public var pageSize = 240

    private var connected = false
    private var hostSubscribed = false
    private var chats: Set<UUID> = []

    public init(snapshot: ProjectsSnapshot, transcripts: [UUID: [TranscriptMessage]] = [:]) {
        self.snapshot = snapshot
        self.transcripts = transcripts
        journal = HostJournal()
        _ = journal.update(snapshot)
    }

    public func connect() {
        connected = true
        hostSubscribed = false
        chats = []
    }

    public func disconnect() {
        connected = false
        hostSubscribed = false
        chats = []
    }

    /// The Mac app quit and opened again: a new epoch, nothing subscribed.
    public func restart() {
        journal = HostJournal()
        _ = journal.update(snapshot)
        disconnect()
    }

    /// What the Mac sends back for one message from the device.
    public func receive(_ message: SyncClientMessage) -> [SyncServerMessage] {
        guard connected else { return [] }
        switch message {
        case .subscribeHost(let since):
            hostSubscribed = true
            switch journal.catchUp(from: since) {
            case .current: return [.live(journal.live)]
            case .patches(let missed): return missed.map { .hostPatch(position: $0.position, patch: $0.patch) } + [.live(journal.live)]
            case .reset(let position, let snapshot, let live): return [.hostReset(position: position, snapshot: snapshot, live: live)]
            }
        case .subscribeChat(let chat, let after):
            chats.insert(chat)
            let messages = transcripts[chat] ?? []
            if let after, let index = messages.lastIndex(where: { $0.id == after }), messages.count - index <= pageSize {
                return [.chatAppend(sessionID: chat, messages: Array(messages[(index + 1)...]))]
            }
            return [.chatReset(sessionID: chat, messages: Array(messages.suffix(pageSize)), hasMore: messages.count > pageSize)]
        case .unsubscribeChat(let chat):
            chats.remove(chat)
            return []
        case .earlierChat(let chat, let before):
            let messages = transcripts[chat] ?? []
            guard let index = messages.firstIndex(where: { $0.id == before }) else { return [] }
            let start = max(0, index - pageSize)
            return [.chatEarlier(sessionID: chat, messages: Array(messages[start..<index]), hasMore: start > 0)]
        case .command(let command):
            if let receipt = ledger[command.id] { return [.receipt(receipt)] }
            let (receipt, effects) = apply(command)
            ledger[command.id] = receipt
            return effects + [.receipt(receipt)]
        case .watchArtifacts, .unwatchArtifacts, .watchDay, .unwatchDay:
            return []
        case .devices:
            return [.devices([], current: nil)]
        }
    }

    private func apply(_ command: SyncCommand) -> (SyncReceipt, [SyncServerMessage]) {
        switch command.body {
        case .answer(let chat, let requestID, _), .answerQuestions(let chat, let requestID, _):
            guard session(chat)?.requestID == requestID else {
                return (SyncReceipt(id: command.id, outcome: .stale, problem: "This request changed."), [])
            }
            applied.append(command.id)
            let effects = change { snapshot in
                snapshot.updateSession(chat) {
                    $0.activity = .working
                    $0.question = nil
                    $0.questions = nil
                    $0.command = nil
                    $0.isAllowOrDeny = false
                }
            }
            return (SyncReceipt(id: command.id, outcome: .applied), effects)
        case .message(let message):
            switch message {
            case .reply(let chat, let text):
                guard session(chat) != nil else {
                    return (SyncReceipt(id: command.id, outcome: .refused, problem: "That session is closed."), [])
                }
                applied.append(command.id)
                let effects = write(TranscriptMessage(id: "user-\(command.id)", role: .user, text: text), to: chat)
                return (SyncReceipt(id: command.id, outcome: .applied), effects)
            default:
                applied.append(command.id)
                return (SyncReceipt(id: command.id, outcome: .applied), [])
            }
        }
    }

    private func session(_ id: UUID) -> CompanionSession? {
        snapshot.projects.lazy.flatMap(\.sessions).first { $0.id == id }
    }

    /// Changes the Mac's state. Returns what a subscribed device is sent.
    @discardableResult
    public func change(_ mutate: (inout ProjectsSnapshot) -> Void) -> [SyncServerMessage] {
        mutate(&snapshot)
        let update = journal.update(snapshot)
        guard connected, hostSubscribed else { return [] }
        var out: [SyncServerMessage] = []
        if let (position, patch) = update.patch { out.append(.hostPatch(position: position, patch: patch)) }
        if !update.live.isEmpty { out.append(.live(update.live)) }
        return out
    }

    /// Writes a message into a conversation. Returns what a device reading
    /// it is sent.
    @discardableResult
    public func write(_ message: TranscriptMessage, to chat: UUID) -> [SyncServerMessage] {
        transcripts[chat, default: []].append(message)
        guard connected, chats.contains(chat) else { return [] }
        return [.chatAppend(sessionID: chat, messages: [message])]
    }
}

extension ProjectsSnapshot {
    /// Changes one session wherever it is.
    public mutating func updateSession(_ id: UUID, _ change: (inout CompanionSession) -> Void) {
        for p in projects.indices {
            if let s = projects[p].sessions.firstIndex(where: { $0.id == id }) {
                change(&projects[p].sessions[s])
                return
            }
        }
    }
}
