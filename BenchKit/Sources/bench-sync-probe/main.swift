import BenchKit
import CryptoKit
import Foundation

// bench-sync-probe: pairs with a Mac like the new app does, then follows
// its sync stream and prints what arrives.
//
//   bench-sync-probe enroll '<bench://enroll?… or bench://pair?…>' [--dir <folder>]
//   bench-sync-probe watch [--dir <folder>] [--chat <session id>] [--seconds <n>]
//   bench-sync-probe reply <session id> <text> [--dir <folder>]
//
// The folder (default ./.sync-probe) keeps the probe's key and pairing.

struct SoftwareSigner: DeviceSigner {
    let key: P256.Signing.PrivateKey
    var publicKey: Data { key.publicKey.x963Representation }
    func sign(_ data: Data) throws -> Data { try key.signature(for: data).rawRepresentation }
}

func option(_ name: String) -> String? {
    let args = CommandLine.arguments
    guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
    return args[index + 1]
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let folder = URL(fileURLWithPath: option("--dir") ?? ".sync-probe")
try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
let keyFile = folder.appending(path: "key")
let pairingFile = folder.appending(path: "pairing.json")

func signer() -> SoftwareSigner {
    if let data = try? Data(contentsOf: keyFile), let key = try? P256.Signing.PrivateKey(rawRepresentation: data) {
        return SoftwareSigner(key: key)
    }
    let key = P256.Signing.PrivateKey()
    try? key.rawRepresentation.write(to: keyFile, options: .atomic)
    return SoftwareSigner(key: key)
}

func savedPairing() -> MacPairing {
    guard let data = try? Data(contentsOf: pairingFile), let pairing = try? JSONDecoder().decode(MacPairing.self, from: data) else {
        fail("Not paired. Run: bench-sync-probe enroll '<pairing url>'")
    }
    return pairing
}

func save(_ pairing: MacPairing) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try? encoder.encode(pairing).write(to: pairingFile, options: .atomic)
}

func line(_ text: String) {
    let stamp = Date.now.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
    print("[\(stamp)] \(text)")
    fflush(stdout)
}

func describe(_ message: SyncServerMessage) -> String {
    switch message {
    case .hostReset(let position, let snapshot, let live):
        let sessions = snapshot.projects.reduce(0) { $0 + $1.sessions.count }
        return "hostReset \(position.epoch.prefix(6))#\(position.seq): \(snapshot.projects.count) projects, \(sessions) sessions, live for \(live.count)"
    case .hostPatch(let position, let patch):
        let names = patch.upserts.map(\.name).joined(separator: ", ")
        return "hostPatch #\(position.seq): upserts [\(names)] removed \(patch.removed.count)\(patch.order == nil ? "" : " reordered")\(patch.meta == nil ? "" : " meta")"
    case .live(let live):
        return "live: " + live.map { "\($0.key.uuidString.prefix(8))=\($0.value.action ?? "-")" }.sorted().joined(separator: " ")
    case .chatReset(let id, let messages, let hasMore):
        return "chatReset \(id.uuidString.prefix(8)): \(messages.count) messages, hasMore \(hasMore), last \(messages.last?.id ?? "-")"
    case .chatAppend(let id, let messages):
        return "chatAppend \(id.uuidString.prefix(8)): " + messages.map { "\($0.role.rawValue): \($0.text.prefix(60))" }.joined(separator: " | ")
    case .chatEarlier(let id, let messages, let hasMore):
        return "chatEarlier \(id.uuidString.prefix(8)): \(messages.count), hasMore \(hasMore)"
    case .receipt(let receipt):
        return "receipt \(receipt.id): \(receipt.outcome)\(receipt.problem.map { " (\($0))" } ?? "")"
    case .artifacts(let id, let links):
        return "artifacts \(id.uuidString.prefix(8)): \(links.count)"
    case .day(let daysBack, _):
        return "day \(daysBack)"
    case .devices(let devices, let current):
        return "devices: " + devices.map { "\($0.name)\($0.id == current ? " (this one)" : "")" }.joined(separator: ", ")
    }
}

@MainActor
func run() async {
    let args = CommandLine.arguments
    guard args.count >= 2 else { fail("usage: bench-sync-probe enroll <url> | watch | reply <session> <text>") }
    switch args[1] {
    case "enroll":
        guard args.count >= 3, let url = URL(string: args[2]), let (offer, code) = MacPairing.offer(from: url) else {
            fail("That isn't a pairing code.")
        }
        do {
            let pairing = try await MacLink.enroll(offer, code: code, deviceName: "Sync probe", signer: signer())
            save(pairing)
            line("Paired with \(pairing.name) over \(pairing.lastPath ?? "?"). Mac key \(pairing.macKey). Relay: \(pairing.relay == nil ? "no" : "yes")")
        } catch {
            fail("Pairing failed: \(error.localizedDescription)")
        }
    case "watch", "reply", "add", "tab":
        let store = MemorySyncStore()
        let link = MacLink(pairing: savedPairing(), signer: signer(), store: store)
        link.onPairingChange = save
        link.onMessage = { message in
            if case .sync(let sync) = message { line(describe(sync)) }
        }
        var lastState: MacLink.State?
        let seconds = Double(option("--seconds") ?? "30") ?? 30
        link.start()
        let start = Date.now
        if args[1] == "watch", let chat = option("--chat").flatMap(UUID.init(uuidString:)) { link.session.openChat(chat) }
        var replied = false
        while Date.now.timeIntervalSince(start) < seconds {
            if link.state != lastState {
                lastState = link.state
                line("state: \(link.state)")
                if case .needsPairing = link.state { exit(2) }
            }
            if ["reply", "add", "tab"].contains(args[1]), !replied, link.isConnected, store.hostPosition != nil, args.count >= 3 {
                replied = true
                let body: ClientMessage
                switch args[1] {
                case "add": body = .addProject(path: args[2])
                case "tab":
                    guard let project = UUID(uuidString: args[2]) ?? store.current.projects.first(where: { $0.name == args[2] })?.id else {
                        fail("No project \(args[2]).")
                    }
                    body = .newClaudeTab(projectID: project, prompt: args.count >= 4 ? args[3] : nil)
                default:
                    guard let chat = UUID(uuidString: args[2]), args.count >= 4 else { fail("reply <session> <text>") }
                    body = .reply(sessionID: chat, text: args[3])
                }
                let command = SyncCommand(id: UUID().uuidString, body: .message(body))
                store.save(command)
                link.session.flush()
                line("sent \(command.id)")
            }
            if args[1] != "watch", replied, store.pendingCommands().isEmpty {
                try? await Task.sleep(for: .seconds(2))  // the changes it makes
                break
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let snapshot = store.current
        line("done: \(snapshot.projects.count) projects at #\(store.hostPosition?.seq ?? 0); " +
             snapshot.projects.prefix(8).map { "\($0.name) (\($0.sessions.count))" }.joined(separator: ", "))
        for project in snapshot.projects {
            for session in project.sessions { line("  \(project.name) / \(session.title) \(session.id) \(session.activity)") }
        }
        for (id, messages) in store.chats { line("chat \(id.uuidString.prefix(8)): \(messages.count) kept") }
        link.stop()
    default:
        fail("Unknown command \(args[1]).")
    }
}

await run()
