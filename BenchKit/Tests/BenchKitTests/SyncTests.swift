import CryptoKit
import Foundation
import Testing
@testable import BenchKit

/// A small seeded random generator, so a failing run can be repeated.
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(_ seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

enum SyncFixtures {
    static func uuid(_ n: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", n))!
    }

    static func snapshot(projects: Int = 4, sessions: Int = 2) -> ProjectsSnapshot {
        ProjectsSnapshot(projects: (0..<projects).map { p in
            CompanionProject(id: uuid(p), name: "Project \(p)", repoName: "project-\(p)", path: "/tmp/p\(p)", activity: .idle,
                             sessions: (0..<sessions).map { s in
                                 CompanionSession(id: uuid(1000 + p * 10 + s), title: "Session \(s)", activity: .idle, canReply: true)
                             })
        })
    }

    /// Changes something at random, the way a Mac's sidebar changes.
    static func mutate(_ snapshot: inout ProjectsSnapshot, using random: inout SeededRandom, nextID: inout Int) {
        let roll = Int.random(in: 0..<100, using: &random)
        if snapshot.projects.isEmpty || roll < 6 {
            nextID += 1
            snapshot.projects.insert(CompanionProject(id: uuid(nextID), name: "New \(nextID)", repoName: "n", path: "/tmp/n",
                                                      activity: .idle,
                                                      sessions: [CompanionSession(id: uuid(50_000 + nextID), title: "S", activity: .idle)]),
                                     at: Int.random(in: 0...snapshot.projects.count, using: &random))
            return
        }
        let p = Int.random(in: 0..<snapshot.projects.count, using: &random)
        switch roll {
        case 6..<10:
            snapshot.projects.remove(at: p)
        case 10..<16:
            let moved = snapshot.projects.remove(at: p)
            snapshot.projects.insert(moved, at: Int.random(in: 0...snapshot.projects.count, using: &random))
        case 16..<22:
            snapshot.projects[p].name = "Renamed \(Int.random(in: 0..<1000, using: &random))"
        case 22..<26:
            snapshot.selectedProjectID = snapshot.projects[p].id
        default:
            guard !snapshot.projects[p].sessions.isEmpty else { return }
            let s = Int.random(in: 0..<snapshot.projects[p].sessions.count, using: &random)
            let kinds: [ActivityKind] = [.idle, .working, .waiting, .done]
            if roll < 55 {
                // Live state only, the common case.
                snapshot.projects[p].sessions[s].action = "Step \(Int.random(in: 0..<1000, using: &random))"
                snapshot.projects[p].sessions[s].contextTokens = Int.random(in: 0..<200_000, using: &random)
            } else {
                let kind = kinds.randomElement(using: &random)!
                snapshot.projects[p].sessions[s].activity = kind
                snapshot.projects[p].sessions[s].since = Date(timeIntervalSince1970: Double(Int.random(in: 0..<1_000_000, using: &random)))
                snapshot.projects[p].sessions[s].question = kind == .waiting ? "Run git push?" : nil
                snapshot.projects[p].sessions[s].isAllowOrDeny = kind == .waiting
            }
        }
    }
}

struct HostJournalTests {
    @Test func patchesRebuildTheSnapshot() {
        var random = SeededRandom(7)
        var truth = SyncFixtures.snapshot()
        var journal = HostJournal()
        var nextID = 100
        _ = journal.update(truth)
        var copy = journal.snapshot
        for _ in 0..<2000 {
            SyncFixtures.mutate(&truth, using: &random, nextID: &nextID)
            if let (_, patch) = journal.update(truth).patch { copy = copy.applying(patch) }
            #expect(copy == journal.snapshot)
        }
        #expect(copy.projects.map(\.id) == truth.projects.map(\.id))
        #expect(copy.projects == truth.projects.map(\.stable))
    }

    @Test func liveStateIsNotAPatch() {
        var truth = SyncFixtures.snapshot()
        var journal = HostJournal()
        _ = journal.update(truth)
        truth.updateSession(SyncFixtures.uuid(1000)) { $0.action = "Editing Theme.swift" }
        let update = journal.update(truth)
        #expect(update.patch == nil)
        #expect(update.live[SyncFixtures.uuid(1000)]?.action == "Editing Theme.swift")
    }

    @Test func catchUpGivesPatchesOrAReset() {
        var truth = SyncFixtures.snapshot()
        var journal = HostJournal(keeps: 3)
        _ = journal.update(truth)
        let start = journal.position
        for n in 0..<2 {
            truth.projects[0].name = "Name \(n)"
            _ = journal.update(truth)
        }
        guard case .patches(let missed) = journal.catchUp(from: start) else { Issue.record("expected patches"); return }
        #expect(missed.count == 2)
        if case .current = journal.catchUp(from: journal.position) {} else { Issue.record("expected current") }
        for n in 0..<5 {
            truth.projects[0].name = "Later \(n)"
            _ = journal.update(truth)
        }
        if case .reset = journal.catchUp(from: start) {} else { Issue.record("expected a reset past the history") }
        if case .reset = journal.catchUp(from: SyncPosition(epoch: "other", seq: 1)) {} else { Issue.record("expected a reset for another epoch") }
    }

    @Test func requestIDsFollowTheRequest() {
        var session = CompanionSession(id: SyncFixtures.uuid(1), title: "S", activity: .idle)
        #expect(session.requestID == nil)
        session.activity = .waiting
        session.question = "Run git push?"
        session.command = "git push origin main"
        let first = session.requestID
        #expect(first != nil)
        #expect(session.stable.requestID == first)
        session.command = "git push --force origin main"
        #expect(session.requestID != first)
    }
}

struct DeviceHandshakeTests {
    let macKey = P256.Signing.PrivateKey()
    let deviceKey = P256.Signing.PrivateKey()
    var macFingerprint: String { DeviceKeys.fingerprint(macKey.publicKey.x963Representation) }
    var deviceFingerprint: String { DeviceKeys.fingerprint(deviceKey.publicKey.x963Representation) }

    @Test func pairingThenSealedTraffic() throws {
        let device = DeviceHandshake.Device(device: nil)
        let mac = try DeviceHandshake.Mac(hello: device.hello, macKey: macKey)
        let enrollment = DeviceEnrollment(publicKey: deviceKey.publicKey.x963Representation, name: "Test iPhone", code: "abc")
        var (deviceChannel, proof) = try device.finish(challenge: mac.challenge, macFingerprint: macFingerprint, enrollment: enrollment) {
            try deviceKey.signature(for: $0).rawRepresentation
        }
        var (macChannel, outcome) = try mac.finish(proof: proof) { _ in nil }
        guard case .enrolling(let id, _, let name, let code) = outcome else { Issue.record("expected enrolling"); return }
        #expect(id == deviceFingerprint)
        #expect(name == "Test iPhone")
        #expect(code == "abc")
        let sealed = try macChannel.seal(Data("welcome".utf8))
        #expect(try deviceChannel.open(sealed) == Data("welcome".utf8))
        let back = try deviceChannel.seal(Data("features".utf8))
        #expect(try macChannel.open(back) == Data("features".utf8))
        // A replayed frame doesn't open.
        #expect(throws: (any Error).self) { try macChannel.open(back) }
    }

    @Test func aKnownDeviceIsCheckedAgainstItsKey() throws {
        let device = DeviceHandshake.Device(device: deviceFingerprint)
        let mac = try DeviceHandshake.Mac(hello: device.hello, macKey: macKey)
        let (_, proof) = try device.finish(challenge: mac.challenge, macFingerprint: macFingerprint, enrollment: nil) {
            try deviceKey.signature(for: $0).rawRepresentation
        }
        let known = deviceKey.publicKey.x963Representation
        let (_, outcome) = try mac.finish(proof: proof) { $0 == deviceFingerprint ? known : nil }
        guard case .known(let id) = outcome else { Issue.record("expected known"); return }
        #expect(id == deviceFingerprint)
        // A removed device is turned away.
        #expect(throws: DeviceHandshakeError.unknownDevice) { try mac.finish(proof: proof) { _ in nil } }
        // So is one signing with some other key.
        let other = P256.Signing.PrivateKey().publicKey.x963Representation
        #expect(throws: DeviceHandshakeError.badSignature) { try mac.finish(proof: proof) { _ in other } }
    }

    @Test func aDeviceRefusesAnotherMac() throws {
        let device = DeviceHandshake.Device(device: nil)
        let impostor = try DeviceHandshake.Mac(hello: device.hello, macKey: P256.Signing.PrivateKey())
        #expect(throws: DeviceHandshakeError.wrongMac) {
            try device.finish(challenge: impostor.challenge, macFingerprint: macFingerprint, enrollment: nil) { $0 }
        }
        // The right key's fingerprint with someone else's signature.
        var forged = try DeviceHandshake.Mac(hello: device.hello, macKey: macKey).challenge
        forged.signature = try P256.Signing.PrivateKey().signature(for: Data("x".utf8)).rawRepresentation
        #expect(throws: DeviceHandshakeError.badSignature) {
            try device.finish(challenge: forged, macFingerprint: macFingerprint, enrollment: nil) { $0 }
        }
    }

    @Test func constantTimeComparison() {
        #expect(constantTimeEquals("abc", "abc"))
        #expect(!constantTimeEquals("abc", "abd"))
        #expect(!constantTimeEquals("abc", "abcd"))
        #expect(!constantTimeEquals("", "a"))
    }
}

/// The phone and a Mac over a network that drops connections at every
/// step, loses whatever was in flight, and makes the phone send commands
/// again. However it goes, the phone has to end up with the Mac's state,
/// and every command has to be applied exactly once.
@MainActor
struct HostileNetworkTests {
    @MainActor
    final class Harness {
        var random: SeededRandom
        let mac: FakeMac
        let store = MemorySyncStore()
        let session: SyncSession
        var toMac: [SyncClientMessage] = []
        var toPhone: [SyncServerMessage] = []
        var up = false
        var nextID = 200
        var sent = 0
        let chats: [UUID]

        init(seed: UInt64) {
            random = SeededRandom(seed)
            let snapshot = SyncFixtures.snapshot()
            chats = Array(snapshot.projects.flatMap(\.sessions).map(\.id).prefix(3))
            var transcripts: [UUID: [TranscriptMessage]] = [:]
            for chat in chats {
                transcripts[chat] = (0..<30).map { TranscriptMessage(id: "\(chat)-\($0)", role: .assistant, text: "Message \($0)") }
            }
            mac = FakeMac(snapshot: snapshot, transcripts: transcripts)
            mac.pageSize = 20
            session = SyncSession(store: store)
        }

        func connect() {
            mac.connect()
            up = true
            session.connected { [unowned self] in toMac.append($0) }
        }

        /// The connection drops: everything in flight both ways is lost.
        func drop() {
            toMac = []
            toPhone = []
            up = false
            mac.disconnect()
            session.disconnected()
        }

        func deliverToMac() {
            guard up, !toMac.isEmpty else { return }
            let message = toMac.removeFirst()
            toPhone.append(contentsOf: mac.receive(message))
        }

        func deliverToPhone() {
            guard up, !toPhone.isEmpty else { return }
            session.receive(toPhone.removeFirst())
        }

        func step() {
            let roll = Int.random(in: 0..<100, using: &random)
            switch roll {
            case 0..<4:
                if up { drop() } else { connect() }
            case 4..<6:
                if !up { connect() }
            case 6..<8:
                mac.restart()
                if up { drop() }
            case 8..<20:
                toPhone.append(contentsOf: mac.change { SyncFixtures.mutate(&$0, using: &random, nextID: &nextID) })
            case 20..<26:
                let chat = chats.randomElement(using: &random)!
                toPhone.append(contentsOf: mac.write(TranscriptMessage(id: "mac-\(sent)-\(roll)-\(nextID)", role: .assistant,
                                                                       text: "More"), to: chat))
                nextID += 1
            case 26..<32:
                // The phone replies, or answers whatever it sees asked.
                sent += 1
                let chat = chats.randomElement(using: &random)!
                if let waiting = store.current.projects.flatMap(\.sessions).first(where: { $0.requestID != nil }), Bool.random(using: &random) {
                    store.save(SyncCommand(id: "cmd-\(sent)", body: .answer(sessionID: waiting.id, requestID: waiting.requestID!, allow: true)))
                } else {
                    store.save(SyncCommand(id: "cmd-\(sent)", body: .message(.reply(sessionID: chat, text: "Reply \(sent)"))))
                }
                session.flush()
            case 32..<36:
                let chat = chats.randomElement(using: &random)!
                if session.openChats.contains(chat) { session.closeChat(chat) } else { session.openChat(chat) }
            case 36..<38:
                // A retry storm: the same commands again on the same connection.
                if up { for command in store.pendingCommands() { toMac.append(.command(command)) } }
            case 38..<70:
                deliverToMac()
            default:
                deliverToPhone()
            }
        }

        /// A clean connection, with everything delivered.
        func settle() {
            if up { drop() }
            for chat in chats { session.openChat(chat) }
            connect()
            var guardCount = 0
            while (!toMac.isEmpty || !toPhone.isEmpty), guardCount < 100_000 {
                deliverToMac()
                deliverToPhone()
                guardCount += 1
            }
        }
    }

    @Test(arguments: Array(1...60) as [UInt64])
    func convergesAndAppliesEachCommandOnce(seed: UInt64) {
        let harness = Harness(seed: seed)
        for _ in 0..<1500 { harness.step() }
        harness.settle()

        let mac = harness.mac, store = harness.store
        #expect(store.hostPosition == mac.journal.position)
        #expect(store.current == mac.snapshot, "the phone's project list differs from the Mac's (seed \(seed))")
        for chat in harness.chats {
            let theirs = mac.transcripts[chat] ?? []
            let mine = store.chats[chat] ?? []
            #expect(theirs.suffix(mine.count).map(\.id) == mine.map(\.id), "conversation \(chat) differs (seed \(seed))")
            #expect(mine.last?.id == theirs.last?.id)
        }
        #expect(store.pendingCommands().isEmpty, "every command has a receipt")
        #expect(Set(mac.applied).count == mac.applied.count, "a command was applied twice (seed \(seed))")
        for command in store.outbox {
            let receipt = store.receipts[command.id]
            #expect(receipt != nil)
            if receipt?.outcome == .applied { #expect(mac.applied.contains(command.id)) }
        }
        // Each reply that was applied is in its conversation once.
        for command in store.outbox {
            guard case .message(.reply(let chat, _)) = command.body, store.receipts[command.id]?.outcome == .applied else { continue }
            #expect((mac.transcripts[chat] ?? []).filter { $0.id == "user-\(command.id)" }.count == 1)
        }
    }
}
