import CryptoKit
import Foundation

// The sync protocol: how the new iPhone app keeps its own copy of a Mac's
// state. It travels in the same WebSocket as the rest of the companion
// protocol, inside `ClientMessage.sync` and `ServerMessage.sync`, and only
// between a Mac and a client that both list `CompanionFeature.sync`.
//
// Three ideas carry it (docs/sync-protocol.md has the whole of it):
//
// - Positions. The Mac numbers every change to its project list. A client
//   subscribes with the last position it has and gets only what came after,
//   or a reset when it's too far behind or the Mac restarted (a new epoch).
// - Live state. What a session is doing this second (its current step,
//   its last few tools, its note) changes far more often than anything
//   else and isn't worth keeping, so it travels apart from the patches.
// - Receipts. Every action carries an id the phone made. The Mac applies
//   each id once and answers with a receipt, and a repeat gets the first
//   receipt again without doing anything.

extension CompanionFeature {
    /// The sync protocol: positions, patches, live state, conversations
    /// that resume by message id, and commands with receipts.
    public static let sync = "sync"
}

/// Where a client is in a Mac's history of changes. `epoch` changes each
/// time the Mac's companion starts, which makes every older position stale.
public struct SyncPosition: Codable, Sendable, Hashable {
    public var epoch: String
    public var seq: Int

    public init(epoch: String, seq: Int) {
        self.epoch = epoch
        self.seq = seq
    }
}

/// The settings that sit beside the project list.
public struct HostMeta: Codable, Sendable, Hashable {
    public var selectedProjectID: UUID?
    public var groups: [CompanionGroup]?
    public var claudeAccounts: [CompanionClaudeAccount]?
    public var inactiveAfter: TimeInterval?

    public init(selectedProjectID: UUID? = nil, groups: [CompanionGroup]? = nil,
                claudeAccounts: [CompanionClaudeAccount]? = nil, inactiveAfter: TimeInterval? = nil) {
        self.selectedProjectID = selectedProjectID
        self.groups = groups
        self.claudeAccounts = claudeAccounts
        self.inactiveAfter = inactiveAfter
    }
}

/// One step in a Mac's history: projects added or changed (each whole,
/// with its sessions, minus their live state), projects removed, the new
/// order when it changed, and the settings when they changed.
public struct HostPatch: Codable, Sendable, Hashable {
    public var upserts: [CompanionProject]
    public var removed: [UUID]
    public var order: [UUID]?
    public var meta: HostMeta?

    public init(upserts: [CompanionProject] = [], removed: [UUID] = [], order: [UUID]? = nil, meta: HostMeta? = nil) {
        self.upserts = upserts
        self.removed = removed
        self.order = order
        self.meta = meta
    }

    public var isEmpty: Bool { upserts.isEmpty && removed.isEmpty && order == nil && meta == nil }
}

/// What a session is doing right now. Never stored on the Mac's side of
/// the history, and only kept in memory on the phone.
public struct SessionLive: Codable, Sendable, Hashable {
    public var action: String?
    public var trail: [ToolAction]?
    public var note: String?
    public var noteAt: Date?
    public var contextTokens: Int?
    public var agents: [AgentStatus]?
    public var isCompacting: Bool

    public init(action: String? = nil, trail: [ToolAction]? = nil, note: String? = nil, noteAt: Date? = nil,
                contextTokens: Int? = nil, agents: [AgentStatus]? = nil, isCompacting: Bool = false) {
        self.action = action
        self.trail = trail
        self.note = note
        self.noteAt = noteAt
        self.contextTokens = contextTokens
        self.agents = agents
        self.isCompacting = isCompacting
    }
}

extension CompanionSession {
    /// The session with its live state taken out, as the history keeps it.
    public var stable: CompanionSession {
        var copy = self
        copy.action = nil
        copy.trail = nil
        copy.note = nil
        copy.noteAt = nil
        copy.contextTokens = nil
        copy.agents = nil
        copy.isCompacting = false
        return copy
    }

    public var live: SessionLive {
        SessionLive(action: action, trail: trail, note: note, noteAt: noteAt, contextTokens: contextTokens,
                    agents: agents, isCompacting: isCompacting)
    }

    /// The session with this live state put back in.
    public func with(_ live: SessionLive?) -> CompanionSession {
        guard let live else { return self }
        var copy = self
        copy.action = live.action
        copy.trail = live.trail
        copy.note = live.note
        copy.noteAt = live.noteAt
        copy.contextTokens = live.contextTokens
        copy.agents = live.agents
        copy.isCompacting = live.isCompacting
        return copy
    }

    /// A name for what the session is asking right now: a permission or
    /// its questions. The same request gives the same id on the Mac and
    /// the phone, so an answer can say which request it's for and the Mac
    /// can refuse one for a request that has since changed. Nil when it
    /// isn't asking anything.
    public var requestID: String? {
        guard activity == .waiting || question != nil || questions?.isEmpty == false else { return nil }
        struct Request: Encodable {
            var session: UUID
            var question: String?
            var command: String?
            var allowOrDeny: Bool
            var questions: [CompanionQuestion]?
            var since: Date?
        }
        let request = Request(session: id, question: question, command: command, allowOrDeny: isAllowOrDeny,
                              questions: questions, since: since)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(request) else { return nil }
        return SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

extension CompanionProject {
    /// The project with each session's live state taken out.
    public var stable: CompanionProject {
        var copy = self
        copy.sessions = sessions.map(\.stable)
        return copy
    }
}

extension ProjectsSnapshot {
    public var meta: HostMeta {
        HostMeta(selectedProjectID: selectedProjectID, groups: groups, claudeAccounts: claudeAccounts, inactiveAfter: inactiveAfter)
    }

    /// The live state of every session, by session id.
    public var live: [UUID: SessionLive] {
        var result: [UUID: SessionLive] = [:]
        for project in projects {
            for session in project.sessions { result[session.id] = session.live }
        }
        return result
    }

    /// The snapshot with this patch applied.
    public func applying(_ patch: HostPatch) -> ProjectsSnapshot {
        var byID = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        var order = projects.map(\.id)
        for id in patch.removed {
            byID[id] = nil
        }
        for project in patch.upserts {
            if byID[project.id] == nil, !order.contains(project.id) { order.append(project.id) }
            byID[project.id] = project
        }
        if let newOrder = patch.order { order = newOrder }
        var copy = self
        var seen: Set<UUID> = []
        copy.projects = order.compactMap { id in seen.insert(id).inserted ? byID[id] : nil }
        if let meta = patch.meta {
            copy.selectedProjectID = meta.selectedProjectID
            copy.groups = meta.groups
            copy.claudeAccounts = meta.claudeAccounts
            copy.inactiveAfter = meta.inactiveAfter
        }
        return copy
    }
}

/// An action from the phone, with the id it was saved under on the phone.
public struct SyncCommand: Codable, Sendable {
    public var id: String
    public var body: SyncCommandBody

    public init(id: String = UUID().uuidString, body: SyncCommandBody) {
        self.id = id
        self.body = body
    }
}

public enum SyncCommandBody: Codable, Sendable {
    /// Allow or deny the request with this id, and nothing else.
    case answer(sessionID: UUID, requestID: String, allow: Bool)
    /// Answer the questions in the request with this id.
    case answerQuestions(sessionID: UUID, requestID: String, answers: [CompanionAnswer])
    /// Any other action, as the companion protocol spells it.
    case message(ClientMessage)
}

/// What became of a command. A command the Mac has seen before gets the
/// receipt it got the first time.
public struct SyncReceipt: Codable, Sendable, Hashable {
    public enum Outcome: String, Codable, Sendable {
        /// Done.
        case applied
        /// Refused, with a reason in `problem`. Sending it again won't help.
        case refused
        /// The request it answered isn't the one on screen any more.
        case stale
    }

    public var id: String
    public var outcome: Outcome
    public var problem: String?
    /// The session a command opened, when it opened one.
    public var projectID: UUID?
    public var sessionID: UUID?
    public var at: Date

    public init(id: String, outcome: Outcome, problem: String? = nil, projectID: UUID? = nil, sessionID: UUID? = nil, at: Date = .now) {
        self.id = id
        self.outcome = outcome
        self.problem = problem
        self.projectID = projectID
        self.sessionID = sessionID
        self.at = at
    }
}

/// Client to Mac, inside `ClientMessage.sync`.
public enum SyncClientMessage: Codable, Sendable {
    /// Start getting the project list from this position, or from scratch.
    case subscribeHost(since: SyncPosition?)
    /// Start getting a conversation, from just after this message id, or
    /// its latest page when nil.
    case subscribeChat(sessionID: UUID, after: String?)
    case unsubscribeChat(sessionID: UUID)
    /// The page before this message.
    case earlierChat(sessionID: UUID, before: String)
    case command(SyncCommand)
    /// Start or stop getting a project's published pages as they change.
    case watchArtifacts(projectID: UUID)
    case unwatchArtifacts(projectID: UUID)
    /// Start or stop getting a day's timeline as it changes.
    case watchDay(daysBack: Int)
    case unwatchDay
    /// The devices paired with this Mac, for Settings.
    case devices
}

/// Mac to client, inside `ServerMessage.sync`.
public enum SyncServerMessage: Codable, Sendable {
    /// Start over with this project list. Live state comes with it.
    case hostReset(position: SyncPosition, snapshot: ProjectsSnapshot, live: [UUID: SessionLive])
    /// The next step after the position before `position`.
    case hostPatch(position: SyncPosition, patch: HostPatch)
    /// Sessions whose live state changed.
    case live([UUID: SessionLive])
    /// Start a conversation over with these messages.
    case chatReset(sessionID: UUID, messages: [TranscriptMessage], hasMore: Bool)
    /// Messages to add to the end of a conversation.
    case chatAppend(sessionID: UUID, messages: [TranscriptMessage])
    /// The page asked for with `earlierChat`.
    case chatEarlier(sessionID: UUID, messages: [TranscriptMessage], hasMore: Bool)
    case receipt(SyncReceipt)
    case artifacts(projectID: UUID, links: [ArtifactLink])
    case day(daysBack: Int, day: CompanionDay)
    case devices([PairedDevice], current: String?)
}

/// A device paired with a Mac by its own key.
public struct PairedDevice: Codable, Sendable, Hashable, Identifiable {
    /// The fingerprint of its public key.
    public var id: String
    public var name: String
    public var publicKey: Data
    public var added: Date
    public var lastSeen: Date?

    public init(id: String, name: String, publicKey: Data, added: Date, lastSeen: Date? = nil) {
        self.id = id
        self.name = name
        self.publicKey = publicKey
        self.added = added
        self.lastSeen = lastSeen
    }
}
