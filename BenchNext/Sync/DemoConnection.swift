import BenchKit
import Foundation
import Observation

/// Try a Demo: the sample Mac the current app uses, in front of which this
/// speaks the sync protocol, so the demo runs through the same store,
/// outbox and screens as a real Mac.
@MainActor
@Observable
final class DemoConnection: MacConnection {
    static let macKey = "demo"

    private(set) var state: MacLink.State = .offline
    let features: Set<String> = [CompanionFeature.sync, CompanionFeature.results, CompanionFeature.interrupt,
                                 CompanionFeature.planUsage, CompanionFeature.artifacts, CompanionFeature.day,
                                 CompanionFeature.slashCommands, CompanionFeature.usage, CompanionFeature.codeReview,
                                 CompanionFeature.sideQuestions]
    @ObservationIgnored let session: SyncSession
    @ObservationIgnored var onMessage: ((ServerMessage) -> Void)?
    @ObservationIgnored private var server: DemoServer?
    @ObservationIgnored private var journal = HostJournal()
    @ObservationIgnored private var subscribed = false

    init(store: SyncStore) {
        session = SyncSession(store: store)
    }

    func start() {
        guard server == nil else { return }
        let server = DemoServer()
        self.server = server
        journal = HostJournal()
        subscribed = false
        server.output = { [weak self] message in self?.fromDemo(message) }
        server.start()
        state = .connected(.local)
        session.connected { [weak self] message in self?.toDemo(message) }
    }

    func stop() {
        server?.stop()
        server = nil
        session.disconnected()
        state = .offline
    }

    func nudge() { start() }

    func send(_ message: ClientMessage) {
        server?.receive(message)
    }

    private func toDemo(_ message: SyncClientMessage) {
        guard let server else { return }
        switch message {
        case .subscribeHost(let since):
            subscribed = true
            switch journal.catchUp(from: since) {
            case .current: session.receive(.live(journal.live))
            case .patches(let missed):
                for (position, patch) in missed { session.receive(.hostPatch(position: position, patch: patch)) }
                session.receive(.live(journal.live))
            case .reset(let position, let snapshot, let live):
                session.receive(.hostReset(position: position, snapshot: snapshot, live: live))
            }
        case .subscribeChat(let id, _):
            server.receive(.watchTranscript(sessionID: id))
        case .unsubscribeChat(let id):
            server.receive(.unwatchTranscript(sessionID: id))
        case .earlierChat(let id, _):
            session.receive(.chatEarlier(sessionID: id, messages: [], hasMore: false))
        case .command(let command):
            let message: ClientMessage = switch command.body {
            case .answer(let id, _, let allow): .answer(sessionID: id, allow: allow)
            case .answerQuestions(let id, _, let answers): .answerQuestions(sessionID: id, answers: answers)
            case .message(let message): message
            }
            var refusal: String?
            let output = server.output
            server.output = { [weak self] reply in
                if case .problem(let text) = reply { refusal = text }
                self?.fromDemo(reply)
            }
            server.receive(message)
            server.output = output
            session.receive(.receipt(SyncReceipt(id: command.id, outcome: refusal == nil ? .applied : .refused, problem: refusal)))
        case .watchArtifacts(let id):
            server.receive(.artifacts(projectID: id))
        case .watchDay(let daysBack):
            server.receive(.day(daysBack: daysBack))
        case .unwatchArtifacts, .unwatchDay:
            break
        case .devices:
            session.receive(.devices([], current: nil))
        }
    }

    private func fromDemo(_ message: ServerMessage) {
        switch message {
        case .projects(let snapshot):
            let update = journal.update(snapshot)
            guard subscribed else { return }
            if let (position, patch) = update.patch { session.receive(.hostPatch(position: position, patch: patch)) }
            if !update.live.isEmpty { session.receive(.live(update.live)) }
        case .transcript(let id, let messages, let replaces, let hasMore):
            session.receive(replaces ? .chatReset(sessionID: id, messages: messages, hasMore: hasMore ?? false)
                                     : .chatAppend(sessionID: id, messages: messages))
        case .earlierTranscript(let id, let messages, let hasMore):
            session.receive(.chatEarlier(sessionID: id, messages: messages, hasMore: hasMore))
        case .welcome, .sent, .pong:
            break
        default:
            onMessage?(message)
        }
    }
}
