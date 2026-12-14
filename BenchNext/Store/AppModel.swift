import BenchKit
import Foundation
import Network
import Observation
import UIKit

/// A session with where it lives, for lists that span every Mac.
struct SessionRef: Identifiable, Hashable {
    let mac: String
    let macName: String
    let project: CompanionProject
    let session: CompanionSession
    var id: UUID { session.id }

    static func == (a: SessionRef, b: SessionRef) -> Bool { a.session == b.session && a.project.id == b.project.id && a.mac == b.mac }
    func hash(into hasher: inout Hasher) { hasher.combine(session.id) }
}

/// The app: every paired Mac, one connection each, all running at once.
@MainActor
@Observable
final class AppModel {
    let database: AppDatabase
    let appearance = Appearance()
    private(set) var macs: [MacState] = []
    /// Macs the 1.x app was paired with that aren't across yet, or just
    /// came across. Empty when there was no 1.x app or it's all done.
    private(set) var oldMacs: [OldMacMove] = []
    @ObservationIgnored private var moving: Task<Void, Never>?
    @ObservationIgnored let key: DeviceKey
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var isActive = false

    /// How long saved conversations are kept, in days.
    var keepDays: Int = UserDefaults.standard.object(forKey: "keepDays") as? Int ?? 30 {
        didSet { UserDefaults.standard.set(keepDays, forKey: "keepDays") }
    }

    init(database: AppDatabase = .open(), demo: Bool = false) {
        self.database = database
        key = DeviceKey.load()
        for stored in database.macs() { add(stored) }
        if demo, macs.isEmpty { startDemo() }
        let handled = OldAppPairings.handled
        oldMacs = OldAppPairings.load().filter { !handled.contains($0.info.host) }
            .map { OldMacMove(host: $0.info.host, name: $0.name, state: .waiting) }
        database.trim(olderThan: keepDays)
    }

    var isPaired: Bool { !macs.isEmpty }
    var isDemo: Bool { macs.contains { $0.id == DemoConnection.macKey } }

    func mac(_ id: String) -> MacState? { macs.first { $0.id == id } }

    // MARK: Lifecycle

    /// The app came to the front: connect everything now.
    func becameActive() {
        isActive = true
        for mac in macs {
            mac.connection.start()
            mac.connection.nudge()
        }
        watchNetwork()
        moveFromOldApp()
    }

    /// The app went to the back. Connections are closed so the system
    /// doesn't do it for us halfway through a frame; the store keeps
    /// everything, and a reconnection resumes from where it was.
    func resignedActive() {
        isActive = false
        for mac in macs {
            mac.saveNow()
            mac.connection.stop()
        }
        database.flush()
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    private func watchNetwork() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor [weak self] in
                guard let self, isActive else { return }
                for mac in macs { mac.connection.nudge() }
            }
        }
        monitor.start(queue: .global(qos: .utility))
        pathMonitor = monitor
    }

    // MARK: Pairing

    /// Pairs with the Mac a scanned code points to. Throws with a reason
    /// that can be shown as it is.
    func pair(_ url: URL) async throws -> MacState {
        guard let (offer, code) = MacPairing.offer(from: url) else {
            throw MacLinkError.rejected("That isn't a Workbench pairing code. Open Workbench on your Mac, go to Settings, then Remote Access, choose Version 2.0 or later, and scan the code.")
        }
        let pairing = try await MacLink.enroll(offer, code: code, deviceName: UIDevice.current.name, signer: key)
        if let demo = mac(DemoConnection.macKey) { remove(demo) }
        if let existing = mac(pairing.id) {
            existing.setPairing(pairing)
            existing.connection.nudge()
            return existing
        }
        database.save(pairing: pairing)
        let state = add(AppDatabase.StoredMac(pairing: pairing))
        if isActive { state.connection.start() }
        return state
    }

    // MARK: Moving over from 1.x

    /// True while the welcome screen should say the Macs are on their way
    /// rather than ask for a code.
    var isMovingNow: Bool { oldMacs.contains { $0.state == .moving } }
    var isMovingOver: Bool { oldMacs.contains { $0.state == .waiting || $0.state == .moving } }

    /// Brings each Mac the 1.x app knew across: the Mac takes the old
    /// pairing's token in place of a scanned code and enrolls this
    /// device's own key. A Mac that can't be reached stays waiting and is
    /// tried again the next time the app opens. One that says no has a
    /// new pairing code, and only scanning it will do.
    func moveFromOldApp() {
        guard moving == nil, oldMacs.contains(where: { $0.state == .waiting }) else { return }
        let old = Dictionary(OldAppPairings.load().map { ($0.info.host, $0.info) }, uniquingKeysWith: { first, _ in first })
        moving = Task { [weak self] in
            guard let self else { return }
            for move in oldMacs where move.state == .waiting {
                guard let url = old[move.host]?.url else { continue }
                setOldMac(move.host, .moving)
                do {
                    let state = try await pair(url)
                    setOldMac(move.host, .moved, name: state.name)
                    OldAppPairings.handled.insert(move.host)
                } catch MacLinkError.rejected {
                    setOldMac(move.host, .needsCode)
                    OldAppPairings.handled.insert(move.host)
                } catch {
                    setOldMac(move.host, .waiting)
                }
            }
            if !oldMacs.contains(where: { $0.state == .waiting }) { OldAppPairings.removeIfReplaced() }
            moving = nil
        }
    }

    /// Stops waiting for a Mac from 1.x, from Settings.
    func forgetOldMac(_ host: String) {
        OldAppPairings.handled.insert(host)
        oldMacs.removeAll { $0.host == host }
    }

    private func setOldMac(_ host: String, _ state: OldMacMove.State, name: String? = nil) {
        guard let index = oldMacs.firstIndex(where: { $0.host == host }) else { return }
        oldMacs[index].state = state
        if let name { oldMacs[index].name = name }
    }

    func startDemo() {
        guard !isDemo else { return }
        let pairing = MacPairing(macKey: DemoConnection.macKey, name: "Demo Mac", host: "demo")
        let state = add(AppDatabase.StoredMac(pairing: pairing))
        state.connection.start()
    }

    func remove(_ mac: MacState) {
        mac.connection.stop()
        macs.removeAll { $0 === mac }
        if mac.id != DemoConnection.macKey { database.forget(mac: mac.id) }
        if macs.isEmpty { GlanceFeed.clear() }
    }

    @discardableResult
    private func add(_ stored: AppDatabase.StoredMac) -> MacState {
        let isDemo = stored.pairing.macKey == DemoConnection.macKey
        let holder = StoreHolder()
        let connection: MacConnection = isDemo ? DemoConnection(store: holder) : MacLink(pairing: stored.pairing, signer: key, store: holder)
        let state = MacState(stored: isDemo ? AppDatabase.StoredMac(pairing: stored.pairing) : stored, connection: connection,
                             database: isDemo ? AppDatabase.open(inMemory: true) : database)
        holder.target = state
        state.onTheme = { [weak self] colors in self?.appearance.update(fromMac: colors) }
        state.onNeedsYou = { _, _ in Haptics.needsYou() }
        if let link = connection as? MacLink {
            link.onPairingChange = { [weak state] pairing in state?.setPairing(pairing) }
        }
        state.onPairingChange = { [weak self] pairing, old in
            guard let self else { return }
            if pairing.id != old { database.rename(mac: old, to: pairing.id) }
            database.save(pairing: pairing)
        }
        macs.append(state)
        return state
    }

    // MARK: Across every Mac

    var allSessions: [SessionRef] {
        macs.flatMap { mac in
            mac.snapshot.projects.flatMap { project in
                project.sessions.map { SessionRef(mac: mac.id, macName: mac.name, project: project, session: $0) }
            }
        }
    }

    func session(_ id: UUID) -> (MacState, CompanionSession, CompanionProject)? {
        for mac in macs {
            if let (session, project) = mac.session(id) { return (mac, session, project) }
        }
        return nil
    }
}

/// Lets a connection be made before the state it fills, which needs the
/// connection to exist.
@MainActor
final class StoreHolder: SyncStore {
    weak var target: MacState?
    var hostPosition: SyncPosition? { target?.hostPosition }
    func resetHost(_ snapshot: ProjectsSnapshot, live: [UUID: SessionLive], at position: SyncPosition) {
        target?.resetHost(snapshot, live: live, at: position)
    }
    func patchHost(_ patch: HostPatch, at position: SyncPosition) { target?.patchHost(patch, at: position) }
    func updateLive(_ live: [UUID: SessionLive]) { target?.updateLive(live) }
    func lastMessageID(in chat: UUID) -> String? { target?.lastMessageID(in: chat) }
    func resetChat(_ chat: UUID, messages: [TranscriptMessage], hasMore: Bool) { target?.resetChat(chat, messages: messages, hasMore: hasMore) }
    func appendChat(_ chat: UUID, messages: [TranscriptMessage]) { target?.appendChat(chat, messages: messages) }
    func prependChat(_ chat: UUID, messages: [TranscriptMessage], hasMore: Bool) {
        target?.prependChat(chat, messages: messages, hasMore: hasMore)
    }
    func pendingCommands() -> [SyncCommand] { target?.pendingCommands() ?? [] }
    func receive(_ receipt: SyncReceipt) { target?.receive(receipt) }
}
