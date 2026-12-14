import BenchKit
import SwiftUI

/// One sheet for every way of starting work: a new session in a project,
/// a new agent on its own branch, or a message to a session that's open.
/// For a Mac that's asleep, it's queued and goes when it wakes.
struct NewTaskSheet: View {
    let request: Router.NewTaskRequest
    @Environment(AppModel.self) private var model
    @Environment(Router.self) private var router
    @Environment(\.dismiss) private var dismiss
    @Environment(\.companionPalette) private var palette
    @State private var text = ""
    @State private var macID: String?
    @State private var projectID: UUID?
    @State private var kind: Kind = .session
    @State private var branch = ""
    @State private var sessionID: UUID?
    @State private var dictation = Dictation()
    @State private var splitting = false
    @State private var showsTickets = false
    @FocusState private var focused: Bool

    enum Kind: String, CaseIterable, Identifiable {
        case session = "New session", agent = "New agent", existing = "Open session"
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("What should Claude do?", text: $text, axis: .vertical)
                        .lineLimit(4...12)
                        .focused($focused)
                    HStack {
                        TalkButton(dictation: dictation) { dictation.prefix = text.isEmpty ? "" : text + " " }
                        Text(dictation.isListening ? "Listening" : "Hold to talk").font(.footnote).foregroundStyle(palette.inkMuted)
                        Spacer()
                    }
                }
                Section("Where") {
                    if model.macs.count > 1 {
                        Picker("Mac", selection: $macID) {
                            ForEach(model.macs) { Text($0.name).tag(Optional($0.id)) }
                        }
                    }
                    Picker("Project", selection: $projectID) {
                        ForEach(projects) { Text($0.name).tag(Optional($0.id)) }
                    }
                    Picker("Start", selection: $kind) {
                        ForEach(Kind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    switch kind {
                    case .agent:
                        TextField("Branch", text: $branch)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.body.monospaced())
                    case .existing:
                        Picker("Session", selection: $sessionID) {
                            ForEach(project?.sessions ?? []) { Text($0.title).tag(Optional($0.id)) }
                        }
                    case .session:
                        EmptyView()
                    }
                }
                if let mac, !mac.isConnected {
                    Section {
                        Label("\(mac.name) isn't reachable. This is saved and sent as soon as it's back.", systemImage: "moon.zzz")
                            .font(.footnote).foregroundStyle(palette.inkMuted)
                    }
                }
                Section {
                    if mac?.features.contains(CompanionFeature.sendTasks) == true {
                        Button { splitting = true } label: { Label("Split into several tasks", systemImage: "square.split.2x1") }
                            .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if mac?.features.contains(CompanionFeature.linearTickets) == true {
                        Button { showsTickets = true } label: { Label("Pick up tickets", systemImage: "ticket") }
                    }
                }
            }
            .navigationTitle("New task")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(mac?.isConnected == false ? "Queue" : "Start", action: start)
                        .disabled(!canStart)
                        .keyboardShortcut(.return, modifiers: .command)
                }
            }
            .navigationDestination(isPresented: $splitting) {
                if let mac { SplitTasksScreen(mac: mac, message: text) { dismiss() } }
            }
            .navigationDestination(isPresented: $showsTickets) {
                if let mac { TicketsScreen(mac: mac) { dismiss() } }
            }
        }
        .onAppear(perform: setUp)
        .onChange(of: dictation.text) { _, said in if !said.isEmpty { text = dictation.prefix + said } }
        .onChange(of: text) { _, new in if kind == .agent, branchWasSuggested { branch = Self.branch(for: new) } }
        .onChange(of: kind) { _, new in if new == .agent, branch.isEmpty { branch = Self.branch(for: text) } }
        .onChange(of: macID) { _, _ in projectID = suggestedProject?.id }
    }

    private var mac: MacState? { macID.flatMap(model.mac) ?? model.macs.first }
    private var projects: [CompanionProject] { mac?.snapshot.topLevel ?? [] }
    private var project: CompanionProject? { projectID.flatMap { id in mac?.project(id) } }
    private var branchWasSuggested: Bool { branch.isEmpty || branch == Self.branch(for: String(text.dropLast())) }

    private var canStart: Bool {
        guard mac != nil, projectID != nil, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        switch kind {
        case .agent: return !branch.isEmpty
        case .existing: return sessionID != nil
        case .session: return true
        }
    }

    /// The project you're most likely to mean: the one asked for, else
    /// the one used last.
    private var suggestedProject: CompanionProject? {
        if let id = request.project, let project = mac?.project(id) { return project }
        return projects.max { a, b in
            let at = { (p: CompanionProject) in p.sessions.compactMap { $0.promptAt ?? $0.since }.max() ?? .distantPast }
            return at(a) < at(b)
        } ?? projects.first
    }

    private func setUp() {
        text = request.text
        macID = request.mac ?? model.macs.first?.id
        projectID = suggestedProject?.id
        focused = true
    }

    private func start() {
        guard let mac, let projectID else { return }
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .session:
            mac.perform(.newClaudeTab(projectID: projectID, prompt: prompt))
        case .agent:
            mac.perform(.newAgent(parentID: projectID, prompt: prompt, branch: branch, base: nil))
        case .existing:
            if let sessionID {
                mac.perform(.reply(sessionID: sessionID, text: prompt), chat: sessionID, text: prompt)
                router.open(.session(mac: mac.id, id: sessionID))
            }
        }
        Haptics.done()
        dismiss()
    }

    static func branch(for text: String) -> String {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.prefix(5)
        return words.isEmpty ? "" : "agent/" + words.joined(separator: "-")
    }
}

/// One message, split by the Mac into tasks to review and start together.
struct SplitTasksScreen: View {
    let mac: MacState
    let message: String
    let done: () -> Void
    @Environment(\.companionPalette) private var palette
    @State private var tasks: [DraftTask] = []
    @State private var asked = false

    var body: some View {
        List {
            if let result = mac.taskSplit, result.message == message {
                if let problem = result.problem { Text(problem).foregroundStyle(DK.error) }
                ForEach($tasks) { $task in
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("Task", text: $task.prompt, axis: .vertical).font(.body)
                        Picker("Project", selection: $task.projectID) {
                            Text("Choose").tag(UUID?.none)
                            ForEach(result.projects, id: \.id) { Text($0.name).tag(Optional($0.id)) }
                        }
                        TextField("Branch", text: $task.branch).font(.caption.monospaced()).textInputAutocapitalization(.never)
                        if let unsure = task.unsure { Text(unsure).font(.caption).foregroundStyle(palette.waiting) }
                    }
                }
                .onDelete { tasks.remove(atOffsets: $0) }
            } else {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Splitting on \(mac.name)…").foregroundStyle(palette.inkMuted)
                }
            }
        }
        .navigationTitle("Tasks")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Start \(tasks.count)") {
                    mac.perform(.startTasks(tasks))
                    Haptics.done()
                    done()
                }
                .disabled(tasks.isEmpty || tasks.contains { $0.projectID == nil })
            }
        }
        .onAppear {
            guard !asked else { return }
            asked = true
            mac.taskSplit = nil
            mac.ask(.splitTasks(message: message))
        }
        .onChange(of: mac.taskSplit) { _, result in
            if let result, result.message == message { tasks = result.tasks }
        }
    }
}

/// Linear tickets: pick some, let the Mac match them to projects, start.
struct TicketsScreen: View {
    let mac: MacState
    let done: () -> Void
    @Environment(\.companionPalette) private var palette
    @State private var picked: Set<String> = []
    @State private var matching = false
    @State private var query = ""

    var body: some View {
        List {
            if matching, let match = mac.ticketMatch {
                ForEach(match.tickets) { ticket in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(ticket.issue.identifier) \(ticket.issue.title)").font(.subheadline.weight(.semibold))
                        Text(match.projects.first { $0.id == ticket.projectID }?.name ?? "No project").font(.caption).foregroundStyle(palette.inkMuted)
                        Text(ticket.branch).font(.caption.monospaced()).foregroundStyle(palette.inkMuted)
                    }
                }
            } else if let list = mac.tickets {
                if let problem = list.problem { Text(problem).foregroundStyle(DK.error) }
                ForEach(list.issues.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) || $0.identifier.localizedCaseInsensitiveContains(query) },
                        id: \.identifier) { issue in
                    Button {
                        if picked.contains(issue.identifier) { picked.remove(issue.identifier) } else { picked.insert(issue.identifier) }
                    } label: {
                        HStack {
                            Image(systemName: picked.contains(issue.identifier) ? "checkmark.circle.fill" : "circle").foregroundStyle(palette.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(issue.title).foregroundStyle(palette.ink)
                                Text("\(issue.identifier) · \(issue.state)").font(.caption).foregroundStyle(palette.inkMuted)
                            }
                        }
                    }
                }
            } else {
                ProgressView()
            }
        }
        .searchable(text: $query)
        .navigationTitle("Tickets")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if matching, let match = mac.ticketMatch {
                    Button("Start \(match.tickets.count)") {
                        mac.perform(.startTickets(match.tickets))
                        done()
                    }
                } else {
                    Button("Next") {
                        matching = true
                        mac.ticketMatch = nil
                        mac.ask(.matchTickets(Array(picked)))
                    }
                    .disabled(picked.isEmpty)
                }
            }
        }
        .onAppear { mac.ask(.linearTickets()) }
    }
}
