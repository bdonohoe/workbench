import Foundation

/// The Mac's numbered history of its project list. Each snapshot it's
/// handed becomes at most one patch (what changed since the last one) and
/// a set of live state changes. A client that's behind gets the patches it
/// missed, or a reset when they've been let go of or the epoch is different.
public struct HostJournal: Sendable {
    public let epoch: String
    public private(set) var seq = 0
    /// How many patches are kept for clients that are behind.
    public let keeps: Int

    private var projects: [UUID: CompanionProject] = [:]
    private var order: [UUID] = []
    private var meta = HostMeta()
    private var history: [(seq: Int, patch: HostPatch)] = []
    public private(set) var live: [UUID: SessionLive] = [:]

    public init(epoch: String = UUID().uuidString, keeps: Int = 500) {
        self.epoch = epoch
        self.keeps = keeps
    }

    public var position: SyncPosition { SyncPosition(epoch: epoch, seq: seq) }

    /// The project list as the history has it: no live state.
    public var snapshot: ProjectsSnapshot {
        var snapshot = ProjectsSnapshot(projects: order.compactMap { projects[$0] })
        snapshot.selectedProjectID = meta.selectedProjectID
        snapshot.groups = meta.groups
        snapshot.claudeAccounts = meta.claudeAccounts
        snapshot.inactiveAfter = meta.inactiveAfter
        return snapshot
    }

    public struct Update: Sendable {
        /// The patch, numbered, when anything kept changed.
        public var patch: (position: SyncPosition, patch: HostPatch)?
        /// Sessions whose live state changed, with their new state. A
        /// session that went away isn't listed.
        public var live: [UUID: SessionLive]
    }

    /// Takes the Mac's latest snapshot.
    public mutating func update(_ latest: ProjectsSnapshot) -> Update {
        var patch = HostPatch()
        var seen: Set<UUID> = []
        var newOrder: [UUID] = []
        for project in latest.projects where seen.insert(project.id).inserted {
            newOrder.append(project.id)
            let stable = project.stable
            if projects[project.id] != stable {
                patch.upserts.append(stable)
                projects[project.id] = stable
            }
        }
        for id in projects.keys where !seen.contains(id) {
            patch.removed.append(id)
            projects[id] = nil
        }
        patch.removed.sort { $0.uuidString < $1.uuidString }
        // The order goes with the patch only when it isn't what applying
        // the rest would give: something moved.
        let implied = order.filter { seen.contains($0) } + newOrder.filter { !order.contains($0) }
        if implied != newOrder { patch.order = newOrder }
        order = newOrder
        if latest.meta != meta {
            meta = latest.meta
            patch.meta = meta
        }

        var liveChanges: [UUID: SessionLive] = [:]
        let latestLive = latest.live
        for (id, state) in latestLive where live[id] != state { liveChanges[id] = state }
        live = latestLive

        guard !patch.isEmpty else { return Update(patch: nil, live: liveChanges) }
        seq += 1
        history.append((seq, patch))
        if history.count > keeps { history.removeFirst(history.count - keeps) }
        return Update(patch: (position, patch), live: liveChanges)
    }

    public enum CatchUp: Sendable {
        /// Up to date already.
        case current
        /// These patches, in order.
        case patches([(position: SyncPosition, patch: HostPatch)])
        /// Start over.
        case reset(position: SyncPosition, snapshot: ProjectsSnapshot, live: [UUID: SessionLive])
    }

    /// What a client at `since` needs to be current.
    public func catchUp(from since: SyncPosition?) -> CatchUp {
        let reset = CatchUp.reset(position: position, snapshot: snapshot, live: live)
        guard let since, since.epoch == epoch, since.seq <= seq else { return reset }
        if since.seq == seq { return .current }
        // The patch right after the client's position has to still be here.
        guard let first = history.first, first.seq <= since.seq + 1 else { return reset }
        let missed = history.filter { $0.seq > since.seq }
            .map { (SyncPosition(epoch: epoch, seq: $0.seq), $0.patch) }
        return .patches(missed)
    }
}
