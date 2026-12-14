import BenchKit
import Foundation
import Observation

/// What a screen needs from a connection to a Mac, real or the demo.
@MainActor
protocol MacConnection: AnyObject {
    var session: SyncSession { get }
    var state: MacLink.State { get }
    var features: Set<String> { get }
    var onMessage: ((ServerMessage) -> Void)? { get set }
    func start()
    func stop()
    func nudge()
    func send(_ message: ClientMessage)
}

extension MacLink: MacConnection {}

/// A sent action and where it stands.
struct Delivery: Identifiable, Equatable {
    enum State: Equatable { case waiting, sent, applied, refused(String), stale(String) }
    var id: String
    var chat: UUID?
    var text: String?
    var state: State
    var created: Date
}

/// One conversation as the phone holds it, loaded when it's opened.
@MainActor
@Observable
final class ChatState {
    let id: UUID
    private(set) var messages: [TranscriptMessage] = []
    private(set) var turns: [TranscriptTurn] = []
    /// Older messages exist, on the phone or on the Mac.
    var hasMore = false
    var isLoadingEarlier = false
    /// True once the Mac has answered this time, so the screen can tell
    /// saved from current.
    var isCurrent = false
    var anchor: String?

    init(id: UUID) { self.id = id }

    func set(_ messages: [TranscriptMessage]) {
        self.messages = messages
        regroup()
    }

    func append(_ new: [TranscriptMessage]) {
        guard !new.isEmpty else { return }
        var kept = messages
        var index: [String: Int] = [:]
        for (i, message) in kept.enumerated() { index[message.id] = i }
        for message in new {
            if let i = index[message.id] { kept[i] = message } else {
                index[message.id] = kept.count
                kept.append(message)
            }
        }
        messages = kept
        regroup()
    }

    func prepend(_ old: [TranscriptMessage]) {
        let ids = Set(messages.map(\.id))
        messages = old.filter { !ids.contains($0.id) } + messages
        regroup()
    }

    private func regroup() {
        turns = TranscriptTurn.group(messages)
    }
}

/// Everything the app knows about one Mac. It's the sync session's store:
/// what the Mac sends lands here and in the database, and screens read it
/// from here.
@MainActor
@Observable
final class MacState: Identifiable, SyncStore {
    private(set) var pairing: MacPairing
    var id: String { pairing.id }
    var name: String { pairing.name }

    /// The project list without live state, as of `position`.
    private(set) var stable = ProjectsSnapshot(projects: [])
    private(set) var live: [UUID: SessionLive] = [:]
    private(set) var position: SyncPosition?
    /// When the Mac last confirmed the list (connected, or a change).
    private(set) var updated: Date?
    /// The list as screens show it, live state laid over.
    private(set) var snapshot = ProjectsSnapshot(projects: [])

    private(set) var chats: [UUID: ChatState] = [:]
    private(set) var deliveries: [String: Delivery] = [:]
    @ObservationIgnored private var pending: [String: SyncCommand] = [:]

    // What the Mac sends outside the sync protocol.
    private(set) var icons: [UUID: Data] = [:]
    var changes: [UUID: ChangesSnapshot] = [:]
    var diffs: [String: [DiffLine]] = [:]
    var files: [UUID: FileListing] = [:]
    var openFiles: [String: FileContent] = [:]
    var fileCode: [String: [CodeRun]] = [:]
    var artifacts: [UUID: [ArtifactLink]] = [:]
    var pastSessions: [UUID: [PastSessionSummary]] = [:]
    var commitReviews: [String: CommitReview] = [:]
    var slashCommands: [UUID: [SlashCommand]] = [:]
    var sideQuestions: [UUID: SideQuestion] = [:]
    var planUsage: PlanUsage?
    var usage: CompanionUsage?
    var day: CompanionDay?
    var folder: FolderListing?
    var taskSplit: TaskSplitResult?
    var tickets: LinearTicketList?
    var ticketMatch: TicketMatchResult?
    var images: [String: TranscriptImage] = [:]
    /// The last problem the Mac reported, shown once.
    var problem: String?
    /// Something just started there (a new tab), for screens waiting on it.
    var started: (project: UUID, session: UUID)?

    let connection: MacConnection
    @ObservationIgnored let database: AppDatabase
    @ObservationIgnored var onTheme: ((TerminalColors?) -> Void)?
    @ObservationIgnored var onNeedsYou: ((CompanionSession, CompanionProject) -> Void)?
    @ObservationIgnored var onPairingChange: ((MacPairing, String) -> Void)?
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    init(stored: AppDatabase.StoredMac, connection: MacConnection, database: AppDatabase) {
        pairing = stored.pairing
        self.connection = connection
        self.database = database
        if let snapshot = stored.snapshot, let position = stored.position {
            stable = snapshot
            self.position = position
            updated = stored.updated
        }
        rebuild()
        for stored in database.commands(since: .now.addingTimeInterval(-86_400)) where stored.mac == pairing.id {
            if let receipt = stored.receipt {
                deliveries[stored.command.id] = Delivery(id: stored.command.id, chat: stored.chat, text: stored.command.text,
                                                         state: receipt.deliveryState, created: stored.created)
            } else {
                pending[stored.command.id] = stored.command
                deliveries[stored.command.id] = Delivery(id: stored.command.id, chat: stored.chat, text: stored.command.text,
                                                         state: .waiting, created: stored.created)
            }
        }
        connection.onMessage = { [weak self] message in self?.receive(message) }
    }

    var state: MacLink.State { connection.state }
    var isConnected: Bool { if case .connected = connection.state { true } else { false } }
    var features: Set<String> { connection.features }

    func setPairing(_ new: MacPairing) {
        let old = pairing.id
        pairing = new
        onPairingChange?(new, old)
    }

    // MARK: SyncStore

    var hostPosition: SyncPosition? { position }

    func resetHost(_ snapshot: ProjectsSnapshot, live: [UUID: SessionLive], at position: SyncPosition) {
        let before = self.snapshot
        stable = snapshot
        self.live = live
        self.position = position
        updated = .now
        rebuild()
        noticeChanges(from: before)
        saveSoon()
    }

    func patchHost(_ patch: HostPatch, at position: SyncPosition) {
        let before = snapshot
        stable = stable.applying(patch)
        self.position = position
        updated = .now
        rebuild()
        noticeChanges(from: before)
        saveSoon()
    }

    func updateLive(_ changes: [UUID: SessionLive]) {
        live.merge(changes) { _, new in new }
        updated = .now
        rebuild()
    }

    func lastMessageID(in chat: UUID) -> String? {
        chats[chat]?.messages.last?.id ?? database.lastMessageID(in: chat)
    }

    func resetChat(_ chat: UUID, messages: [TranscriptMessage], hasMore: Bool) {
        let state = chatState(chat)
        state.set(messages)
        state.hasMore = hasMore
        state.isCurrent = true
        database.save(messages, in: chat, mac: id, change: .reset, hasMore: hasMore)
    }

    func appendChat(_ chat: UUID, messages: [TranscriptMessage]) {
        let state = chatState(chat)
        state.append(messages)
        state.isCurrent = true
        database.save(messages, in: chat, mac: id, change: .append, hasMore: nil)
    }

    func prependChat(_ chat: UUID, messages: [TranscriptMessage], hasMore: Bool) {
        let state = chatState(chat)
        state.prepend(messages)
        state.hasMore = hasMore
        state.isLoadingEarlier = false
        database.save(messages, in: chat, mac: id, change: .prepend, hasMore: hasMore)
    }

    func pendingCommands() -> [SyncCommand] {
        pending.values.sorted { (deliveries[$0.id]?.created ?? .now) < (deliveries[$1.id]?.created ?? .now) }
    }

    func receive(_ receipt: SyncReceipt) {
        pending[receipt.id] = nil
        database.save(receipt)
        if var delivery = deliveries[receipt.id] {
            delivery.state = receipt.deliveryState
            deliveries[receipt.id] = delivery
        }
        if let project = receipt.projectID, let session = receipt.sessionID { started = (project, session) }
    }

    // MARK: Reading

    /// A conversation, from memory or the database, subscribed while open.
    func open(chat id: UUID) -> ChatState {
        let state = chatState(id)
        if state.messages.isEmpty, let saved = database.chat(id) {
            state.set(saved.messages)
            state.hasMore = saved.hasMore
            state.anchor = saved.anchor
        }
        connection.session.openChat(id)
        return state
    }

    func close(chat id: UUID) {
        connection.session.closeChat(id)
    }

    /// Older messages: from the phone's copy first, then the Mac's.
    func loadEarlier(in id: UUID) {
        guard let state = chats[id], !state.isLoadingEarlier, let first = state.messages.first else { return }
        let saved = database.messages(in: id, before: first.id)
        if !saved.isEmpty {
            state.prepend(saved)
            return
        }
        guard state.hasMore, isConnected else { return }
        state.isLoadingEarlier = true
        connection.session.loadEarlier(id, before: first.id)
    }

    private func chatState(_ id: UUID) -> ChatState {
        if let state = chats[id] { return state }
        let state = ChatState(id: id)
        chats[id] = state
        return state
    }

    func project(_ id: UUID) -> CompanionProject? {
        snapshot.projects.first { $0.id == id }
    }

    func session(_ id: UUID) -> (CompanionSession, CompanionProject)? {
        for project in snapshot.projects {
            if let session = project.sessions.first(where: { $0.id == id }) { return (session, project) }
        }
        return nil
    }

    // MARK: Acting

    /// Saves an action and sends it when the Mac can take it. The Mac
    /// applies each one once, however often it's sent.
    @discardableResult
    func perform(_ body: SyncCommandBody, chat: UUID? = nil, text: String? = nil) -> String {
        let command = SyncCommand(id: UUID().uuidString, body: body)
        pending[command.id] = command
        deliveries[command.id] = Delivery(id: command.id, chat: chat, text: text ?? command.text, state: .waiting, created: .now)
        database.save(command, mac: id, chat: chat)
        connection.session.flush()
        if isConnected, var delivery = deliveries[command.id] {
            delivery.state = .sent
            deliveries[command.id] = delivery
        }
        return command.id
    }

    func perform(_ message: ClientMessage, chat: UUID? = nil, text: String? = nil) {
        perform(.message(message), chat: chat, text: text)
    }

    /// Asks for something the Mac answers right away (a diff, a file).
    /// Nothing is kept: it's asked again next time.
    func ask(_ message: ClientMessage) {
        connection.send(message)
    }

    func deliveries(in chat: UUID) -> [Delivery] {
        deliveries.values.filter { $0.chat == chat }.sorted { $0.created < $1.created }
    }

    // MARK: Messages outside sync

    private func receive(_ message: ServerMessage) {
        switch message {
        case .sync(.artifacts(let project, let links)): artifacts[project] = links
        case .sync(.day(_, let day)): self.day = day
        case .sync: break
        case .icons(let new): icons.merge(new) { _, new in new }
        case .changes(let project, let snapshot): changes[project] = snapshot
        case .diff(let project, let change, let lines): diffs["\(project)/\(change)"] = lines
        case .files(let project, let listing): files[project] = listing
        case .file(let project, let path, let content): openFiles["\(project)/\(path)"] = content
        case .fileCode(let project, let path, let runs): fileCode["\(project)/\(path)"] = runs
        case .commitReview(let project, let hash, let review): commitReviews["\(project)/\(hash)"] = review
        case .pastSessions(let project, let sessions): pastSessions[project] = sessions
        case .started(let project, let session): started = (project, session)
        case .problem(let text), .error(let text): problem = text
        case .theme(let colors): onTheme?(colors)
        case .planUsage(let usage): planUsage = usage
        case .usage(let usage): self.usage = usage
        case .day(let day): self.day = day
        case .slashCommands(let project, let commands): slashCommands[project] = commands
        case .image(let image): images[image.id] = image
        case .taskSplit(let result): taskSplit = result
        case .linearTickets(let list): tickets = list
        case .ticketsMatched(let result): ticketMatch = result
        case .sideQuestion(let session, let question): sideQuestions[session] = question
        case .folder(let listing): folder = listing
        case .artifacts(let project, let links): artifacts[project] = links
        case .fileSaved(_, _, let problem): if let problem { self.problem = problem }
        case .projectAdded(_, _, let problem): if let problem { self.problem = problem }
        case .tasksStarted(let failures): if let first = failures.values.first { problem = first }
        case .ticketsStarted(let failures): if let first = failures.values.first { problem = first }
        default: break
        }
    }

    // MARK: Keeping

    private func rebuild() {
        var copy = stable
        if !live.isEmpty {
            copy.projects = copy.projects.map { project in
                var project = project
                project.sessions = project.sessions.map { $0.with(live[$0.id]) }
                return project
            }
        }
        snapshot = copy
    }

    /// Calls out sessions that just started needing you, for a haptic.
    private func noticeChanges(from before: ProjectsSnapshot) {
        guard let onNeedsYou else { return }
        var was: [UUID: ActivityKind] = [:]
        for project in before.projects { for session in project.sessions { was[session.id] = session.activity } }
        for project in snapshot.projects {
            for session in project.sessions where session.activity == .waiting && was[session.id] != nil && was[session.id] != .waiting {
                onNeedsYou(session, project)
            }
        }
    }

    /// The list is written at most once a second.
    private func saveSoon() {
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self else { return }
            saveTask = nil
            if let position { database.save(snapshot: stable, at: position, mac: id) }
        }
    }

    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        if let position { database.save(snapshot: stable, at: position, mac: id) }
    }
}

extension SyncReceipt {
    var deliveryState: Delivery.State {
        switch outcome {
        case .applied: .applied
        case .refused: .refused(problem ?? "The Mac couldn't do that.")
        case .stale: .stale(problem ?? "That changed before your answer got there.")
        }
    }
}

extension SyncCommand {
    /// What was typed, for showing a reply before the Mac has it.
    var text: String? {
        switch body {
        case .message(.reply(_, let text)), .message(.replyWithAttachments(_, let text, _)): text
        default: nil
        }
    }
}
