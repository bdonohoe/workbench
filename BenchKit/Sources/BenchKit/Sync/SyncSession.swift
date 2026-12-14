import Foundation

/// Where a device keeps its copy of one Mac: the app's database, or memory
/// in tests and the demo. Everything the sync session learns goes here, and
/// screens read it from here, never from the network.
@MainActor
public protocol SyncStore: AnyObject {
    var hostPosition: SyncPosition? { get }
    func resetHost(_ snapshot: ProjectsSnapshot, live: [UUID: SessionLive], at position: SyncPosition)
    func patchHost(_ patch: HostPatch, at position: SyncPosition)
    func updateLive(_ live: [UUID: SessionLive])

    /// The id of the newest message kept for a conversation.
    func lastMessageID(in chat: UUID) -> String?
    func resetChat(_ chat: UUID, messages: [TranscriptMessage], hasMore: Bool)
    /// New messages at the end. Ones already kept (by id) are skipped.
    func appendChat(_ chat: UUID, messages: [TranscriptMessage])
    func prependChat(_ chat: UUID, messages: [TranscriptMessage], hasMore: Bool)

    /// Commands saved but without a receipt yet, oldest first.
    func pendingCommands() -> [SyncCommand]
    func receive(_ receipt: SyncReceipt)
}

/// The rules of the sync protocol on the device's side, apart from any
/// network: what to ask for when a connection comes up, and what to do with
/// each thing the Mac sends. One per Mac. Not thread-safe: use it from one
/// actor (the app's main actor).
@MainActor
public final class SyncSession {
    public let store: SyncStore
    /// Conversations on screen, which get subscribed on every connection.
    public private(set) var openChats: Set<UUID> = []
    /// Sends to the Mac while connected, nil while not.
    private var outgoing: ((SyncClientMessage) -> Void)?
    /// Commands sent on this connection, so each goes once per connection.
    private var sentThisConnection: Set<String> = []

    public init(store: SyncStore) {
        self.store = store
    }

    public var isConnected: Bool { outgoing != nil }

    /// A connection is up: catch up on everything from where the store is.
    public func connected(send: @escaping (SyncClientMessage) -> Void) {
        outgoing = send
        sentThisConnection = []
        send(.subscribeHost(since: store.hostPosition))
        for chat in openChats.sorted(by: { $0.uuidString < $1.uuidString }) {
            send(.subscribeChat(sessionID: chat, after: store.lastMessageID(in: chat)))
        }
        flush()
    }

    public func disconnected() {
        outgoing = nil
        sentThisConnection = []
    }

    public func openChat(_ chat: UUID) {
        guard openChats.insert(chat).inserted else { return }
        outgoing?(.subscribeChat(sessionID: chat, after: store.lastMessageID(in: chat)))
    }

    public func closeChat(_ chat: UUID) {
        guard openChats.remove(chat) != nil else { return }
        outgoing?(.unsubscribeChat(sessionID: chat))
    }

    public func loadEarlier(_ chat: UUID, before id: String) {
        outgoing?(.earlierChat(sessionID: chat, before: id))
    }

    /// Sends commands the store holds that haven't gone out on this
    /// connection. Call after saving a new one.
    public func flush() {
        guard let outgoing else { return }
        for command in store.pendingCommands() where sentThisConnection.insert(command.id).inserted {
            outgoing(.command(command))
        }
    }

    /// Sends anything else (watching artifacts, the day, devices).
    public func send(_ message: SyncClientMessage) {
        outgoing?(message)
    }

    public func receive(_ message: SyncServerMessage) {
        switch message {
        case .hostReset(let position, let snapshot, let live):
            store.resetHost(snapshot, live: live, at: position)
        case .hostPatch(let position, let patch):
            guard let current = store.hostPosition, current.epoch == position.epoch else {
                // A patch for a history this device doesn't have: start over.
                outgoing?(.subscribeHost(since: nil))
                return
            }
            if position.seq <= current.seq { return }  // already have it
            if position.seq == current.seq + 1 {
                store.patchHost(patch, at: position)
            } else {
                // Missed one: ask for what came after what's kept.
                outgoing?(.subscribeHost(since: current))
            }
        case .live(let live):
            store.updateLive(live)
        case .chatReset(let chat, let messages, let hasMore):
            store.resetChat(chat, messages: messages, hasMore: hasMore)
        case .chatAppend(let chat, let messages):
            store.appendChat(chat, messages: messages)
        case .chatEarlier(let chat, let messages, let hasMore):
            store.prependChat(chat, messages: messages, hasMore: hasMore)
        case .receipt(let receipt):
            store.receive(receipt)
        case .artifacts, .day, .devices:
            break  // for whoever asked; the app handles these itself
        }
    }
}

/// A `SyncStore` in memory, for tests and the demo.
@MainActor
public final class MemorySyncStore: SyncStore {
    public private(set) var hostPosition: SyncPosition?
    public private(set) var snapshot = ProjectsSnapshot(projects: [])
    public private(set) var live: [UUID: SessionLive] = [:]
    public private(set) var chats: [UUID: [TranscriptMessage]] = [:]
    public private(set) var hasMore: [UUID: Bool] = [:]
    public private(set) var outbox: [SyncCommand] = []
    public private(set) var receipts: [String: SyncReceipt] = [:]

    public init() {}

    public func resetHost(_ snapshot: ProjectsSnapshot, live: [UUID: SessionLive], at position: SyncPosition) {
        self.snapshot = snapshot
        self.live = live
        hostPosition = position
    }

    public func patchHost(_ patch: HostPatch, at position: SyncPosition) {
        snapshot = snapshot.applying(patch)
        hostPosition = position
    }

    public func updateLive(_ changes: [UUID: SessionLive]) {
        live.merge(changes) { _, new in new }
    }

    public func lastMessageID(in chat: UUID) -> String? { chats[chat]?.last?.id }

    public func resetChat(_ chat: UUID, messages: [TranscriptMessage], hasMore: Bool) {
        chats[chat] = messages
        self.hasMore[chat] = hasMore
    }

    public func appendChat(_ chat: UUID, messages: [TranscriptMessage]) {
        var kept = chats[chat] ?? []
        let ids = Set(kept.map(\.id))
        kept.append(contentsOf: messages.filter { !ids.contains($0.id) })
        chats[chat] = kept
    }

    public func prependChat(_ chat: UUID, messages: [TranscriptMessage], hasMore: Bool) {
        let kept = chats[chat] ?? []
        let ids = Set(kept.map(\.id))
        chats[chat] = messages.filter { !ids.contains($0.id) } + kept
        self.hasMore[chat] = hasMore
    }

    public func save(_ command: SyncCommand) {
        outbox.append(command)
    }

    public func pendingCommands() -> [SyncCommand] {
        outbox.filter { receipts[$0.id] == nil }
    }

    public func receive(_ receipt: SyncReceipt) {
        receipts[receipt.id] = receipt
    }

    /// The project list as screens see it: stored sessions with their live
    /// state laid back over them.
    public var current: ProjectsSnapshot {
        var copy = snapshot
        copy.projects = copy.projects.map { project in
            var project = project
            project.sessions = project.sessions.map { $0.with(live[$0.id]) }
            return project
        }
        return copy
    }
}
