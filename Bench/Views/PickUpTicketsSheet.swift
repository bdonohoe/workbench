import BenchKit
import SwiftUI

/// Picks up your Linear tickets: tick the ones to work on, check which
/// project and branch each gets, then start an agent for each.
struct PickUpTicketsSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(TerminalManager.self) private var terminals
    @Environment(\.dismiss) private var dismiss
    @State private var model: PickUpTicketsModel
    @State private var listHeight: CGFloat = 0
    @FocusState private var searchFocused: Bool

    init(model: PickUpTicketsModel = PickUpTicketsModel()) {
        _model = State(initialValue: model)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch model.step {
            case .choose, .matching: choose
            case .review, .starting: review
            }
        }
        .padding(20)
        .frame(width: 620)
        .interactiveDismissDisabled(model.step == .starting)
        .task {
            // A model handed in ready-made, as previews do, is left alone.
            guard model.isLoading else { return }
            await model.load(from: store)
            searchFocused = true
        }
        .onDisappear { model.cancel() }
    }

    // MARK: Choose

    @ViewBuilder private var choose: some View {
        SheetHeader(title: "Pick Up Tickets",
                    detail: "Choose from the Linear tickets assigned to you. You'll check each one's project and branch before anything starts.")

        if !model.isConnected {
            note("Connect Linear to see your tickets here. It takes a personal API key with Read access.")
        } else if model.issues.isEmpty {
            note(model.loadProblem ?? (model.isLoading ? "Asking Linear…" : "Nothing assigned to you in Linear right now."))
        } else {
            @Bindable var model = model
            TextField("Search by title, ticket or label", text: $model.search)
                .textFieldStyle(.roundedBorder)
                .font(.ui(size: 12))
                .focused($searchFocused)
                .disabled(model.step == .matching)
            if model.shown.isEmpty {
                note("Nothing matches “\(model.search)”.")
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(model.shown) { issue in
                            TicketChoiceRow(issue: issue, isChosen: model.chosen.contains(issue.identifier),
                                            isRunning: model.running[issue.identifier] != nil,
                                            toggle: { model.toggle(issue) },
                                            open: { open(issue) })
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
                }
                .frame(height: min(max(listHeight, 1), 420))
                .disabled(model.step == .matching)
            }
            if let problem = model.loadProblem {
                // The list is the last one Linear gave.
                Text(problem)
                    .font(.ui(size: 12))
                    .foregroundStyle(Theme.Status.failed)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        HStack(spacing: 6) {
            if model.step == .matching {
                ProgressView().controlSize(.small)
                Text("Matching tickets to your projects…")
                    .font(.ui(size: 12))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            if model.isConnected {
                Button(continueTitle) { model.match(store: store) }
                    .buttonStyle(.prominent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.step == .matching || model.chosenIssues.isEmpty)
            } else {
                Button("Open Settings") {
                    dismiss()
                    store.settingsSection = .accounts
                }
                .buttonStyle(.prominent)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private var continueTitle: String {
        switch model.chosenIssues.count {
        case 0: "Continue"
        case 1: "Continue with 1 Ticket"
        case let count: "Continue with \(count) Tickets"
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.ui(size: 12))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 90)
    }

    /// Goes to the agent already working on a ticket.
    private func open(_ issue: LinearIssue) {
        guard let id = model.running[issue.identifier] else { return }
        dismiss()
        store.openFromCommandBar(id)
    }

    // MARK: Review

    @ViewBuilder private var review: some View {
        SheetHeader(title: model.tickets.count == 1 ? "1 ticket" : "\(model.tickets.count) tickets",
                    detail: "Each gets its own worktree and agent tab, on the branch Linear suggests. The agent reads the ticket from a file Workbench saves for it.")

        ScrollView {
            VStack(spacing: 10) {
                ForEach(model.tickets) { ticket in
                    TicketCard(ticket: binding(for: ticket.id), model: model)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
        }
        .frame(height: min(max(listHeight, 1), 540))
        .disabled(model.step == .starting)

        if let error = model.error {
            Text(error)
                .font(.ui(size: 12))
                .foregroundStyle(Theme.Status.failed)
                .fixedSize(horizontal: false, vertical: true)
        }

        HStack {
            Button("Choose Different Tickets") { model.chooseAgain() }
                .buttonStyle(.pressable)
                .foregroundStyle(.secondary)
                .disabled(model.step == .starting)
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .disabled(model.step == .starting)
            Button(action: start) {
                if model.step == .starting {
                    ProgressView().controlSize(.small)
                } else {
                    Text(model.tickets.count == 1 ? "Start 1 Agent" : "Start \(model.tickets.count) Agents")
                }
            }
            .buttonStyle(.prominent)
            // ⌘↩, not Return: Return in a field mustn't start agents.
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(model.step == .starting || !model.canStart)
        }
    }

    /// Looks the ticket up by id, so a field committing after its card is
    /// removed writes nothing instead of hitting a stale index.
    private func binding(for id: String) -> Binding<PickupTicket> {
        Binding(
            get: { model.tickets.first { $0.id == id } ?? PickupTicket(issue: LinearIssue(identifier: id, title: "", url: URL(fileURLWithPath: "/"), branchName: "")) },
            set: { ticket in
                guard let index = model.tickets.firstIndex(where: { $0.id == id }) else { return }
                model.tickets[index] = ticket
            }
        )
    }

    private func start() {
        Task {
            if await model.start(store: store, terminals: terminals) { dismiss() }
        }
    }
}

/// One of your tickets in the list, with a tick to pick it up. A ticket
/// that already has an agent offers to take you to it instead.
private struct TicketChoiceRow: View {
    let issue: LinearIssue
    let isChosen: Bool
    let isRunning: Bool
    let toggle: () -> Void
    let open: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Button(action: toggle) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: isRunning ? "circle.dashed" : isChosen ? "checkmark.circle.fill" : "circle")
                        .font(.ui(size: 14))
                        .foregroundStyle(isChosen && !isRunning ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.tertiary))
                    Text(verbatim: issue.identifier)
                        .font(.ui(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(issue.title)
                            .font(.ui(size: 13, weight: .medium))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(issue.summaryLine)
                            .font(.ui(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isRunning)
            .opacity(isRunning ? 0.6 : 1)
            .accessibilityLabel(Text(verbatim: "\(issue.identifier), \(issue.title), \(issue.state)"))
            .accessibilityValue(isRunning ? "Agent running" : isChosen ? "Chosen" : "Not chosen")
            if isRunning {
                Text("Agent running")
                    .font(.ui(size: 11))
                    .foregroundStyle(.secondary)
                Button("Open", action: open)
                    .buttonStyle(.link)
                    .font(.ui(size: 12))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(isHovering && !isRunning ? 0.07 : 0))
        )
        .onHover { isHovering = $0 }
    }
}

/// One ticket about to start: a header with its project and branch, the
/// ticket itself to read, and room to add something for the agent. The
/// ticket's own words can't be edited here. They're someone's request,
/// and the agent gets them as written.
private struct TicketCard: View {
    @Environment(AppStore.self) private var store
    @Environment(ProjectIcons.self) private var icons
    @Binding var ticket: PickupTicket
    let model: PickUpTicketsModel
    @FocusState private var focus: Field?

    private enum Field { case branch, more }

    var body: some View {
        let needsProject = ticket.projectID == nil
        VStack(alignment: .leading, spacing: 0) {
            header(needsProject: needsProject)
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                if needsProject, let unsure = ticket.unsure, !unsure.isEmpty {
                    Text(unsure)
                        .font(.ui(size: 12))
                        .foregroundStyle(ActivityBackground.waiting)
                        .fixedSize(horizontal: false, vertical: true)
                }
                // A ticket with no project says so in its amber header.
                ForEach([needsProject ? nil : model.problems[ticket.id], model.startErrors[ticket.id]].compactMap { $0 }, id: \.self) { line in
                    Text(line)
                        .font(.ui(size: 12))
                        .foregroundStyle(Theme.Status.failed)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !needsProject, model.problems[ticket.id] == nil, !LinearTask.branchKeepsLink(ticket.branch, to: ticket.issue) {
                    Text(LinearTask.unlinkedWarning(for: ticket.issue))
                        .font(.ui(size: 12))
                        .foregroundStyle(ActivityBackground.waiting)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: ticket.issue.identifier)
                        .font(.ui(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(ticket.issue.title)
                            .font(.ui(size: 13, weight: .medium))
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        Text(ticket.issue.summaryLine)
                            .font(.ui(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    Button("Open in Linear") { NSWorkspace.shared.open(ticket.issue.url) }
                        .buttonStyle(.link)
                        .font(.ui(size: 12))
                }
                GrowingTextEditor(text: $ticket.more, placeholder: "Anything to add for the agent? (optional)")
                    .focused($focus, equals: .more)
                    // The editor insets its text; line it up with the rest.
                    .padding(.horizontal, -5)
            }
            .padding(10)
            .background(Color(nsColor: .textBackgroundColor).opacity(focus == .more ? 1 : 0))
            .contentShape(Rectangle())
            .onTapGesture { focus = .more }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .strokeBorder(needsProject ? ActivityBackground.waiting.opacity(0.5)
                          : focus != nil ? Color.primary.opacity(0.4) : Color.primary.opacity(0.12),
                          lineWidth: focus != nil ? 1.5 : 1))
        .animation(.easeOut(duration: 0.12), value: focus)
        // Any edit makes the last start error out of date.
        .onChange(of: ticket) { model.startErrors[ticket.id] = nil }
    }

    private func header(needsProject: Bool) -> some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(model.projects, id: \.id) { project in
                    Button {
                        model.setProject(project.id, for: ticket.id)
                    } label: {
                        if project.id == ticket.projectID {
                            Label(project.name, systemImage: "checkmark")
                        } else {
                            Text(project.name)
                        }
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    icon
                    Text(name ?? "Which project?")
                        .font(.ui(size: Theme.TypeScale.ui, weight: .semibold))
                        .foregroundStyle(needsProject ? AnyShapeStyle(ActivityBackground.waiting) : AnyShapeStyle(.primary))
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.ui(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Choose the project")
            Spacer(minLength: 8)
            Image(systemName: "arrow.triangle.branch")
                .font(.ui(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
            TextField("feat/my-change", text: $ticket.branch)
                .textFieldStyle(.plain)
                .font(.ui(size: Theme.TypeScale.meta, design: .monospaced))
                .focused($focus, equals: .branch)
                .frame(width: 230)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .flatField(focused: focus == .branch)
            Button {
                model.remove(ticket.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.ui(size: 10, weight: .semibold))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .foregroundStyle(.secondary)
            .help("Remove ticket")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(needsProject ? ActivityBackground.waiting.opacity(0.14) : Color.primary.opacity(0.045))
    }

    private var project: Project? {
        ticket.projectID.flatMap { id in store.projects.first { $0.id == id } }
    }

    private var name: String? {
        ticket.projectID.flatMap { id in model.projects.first { $0.id == id }?.name }
    }

    @ViewBuilder private var icon: some View {
        if let project {
            ProjectIcon(project: project, image: icons.image(for: project), size: 18)
        } else {
            UnassignedProjectIcon(size: 18, color: ActivityBackground.waiting)
        }
    }
}

#if DEBUG
/// The sheet with sample tickets for your real projects, drawn to PNGs in
/// light and dark. BENCH_RENDER_PICKUP_SHEET=<folder>.
enum PickUpTicketsSheetPreview {
    static func render(to folder: URL) {
        _ = NSApplication.shared
        let store = AppStore()
        let terminals = TerminalManager(store: store)
        let icons = ProjectIcons()
        let roots = store.projects.filter { !$0.isWorktree }
        roots.forEach(icons.reload)
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))
        func issue(_ id: String, _ title: String, _ state: String, team: String, project: String? = nil, labels: [String] = []) -> LinearIssue {
            let slug = title.lowercased().split(separator: " ").prefix(5).joined(separator: "-")
            return LinearIssue(identifier: id, title: title, url: URL(string: "https://linear.app/acme/issue/\(id)")!,
                               branchName: "matt/\(id.lowercased())-\(slug)", state: state, teamKey: String(id.prefix(3)), teamName: team,
                               project: project, labels: labels)
        }
        let issues = [
            issue("ENG-412", "Sidebar flickers on wake", "In Progress", team: "Engineering", project: "Mac app", labels: ["Bug", "Sidebar"]),
            issue("ENG-418", "Remember the window size per project", "Todo", team: "Engineering", project: "Mac app", labels: ["Feature"]),
            issue("MOB-7", "Add a dark mode toggle", "Todo", team: "Mobile"),
            issue("WEB-31", "Pricing page shows the wrong currency", "Backlog", team: "Website", project: "Marketing site", labels: ["Bug"]),
        ]
        func sample(_ step: PickUpTicketsModel.Step, connected: Bool = true) -> PickUpTicketsModel {
            let model = PickUpTicketsModel()
            model.isLoading = false
            model.isConnected = connected
            model.projects = TaskSplitter.projects(in: store)
            model.issues = connected ? issues : []
            model.running = ["ENG-412": UUID()]
            model.chosen = ["ENG-418", "MOB-7"]
            model.step = step
            model.tickets = [
                PickupTicket(issue: issues[1], projectID: roots.first?.id, more: "Start with a failing test."),
                PickupTicket(issue: issues[2], projectID: roots.dropFirst().first?.id, branch: "feat/dark-toggle"),
                PickupTicket(issue: issues[3], unsure: "Could be the website or the docs site."),
            ]
            return model
        }
        let shots: [(String, PickUpTicketsModel)] = [("choose", sample(.choose)), ("review", sample(.review)),
                                                     ("connect", sample(.choose, connected: false))]
        for (label, model) in shots {
            for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let view = PickUpTicketsSheet(model: model)
                    .environment(store).environment(terminals).environment(icons)
                    .background(Color(nsColor: .windowBackgroundColor))
                let host = NSHostingView(rootView: view)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 900), styleMask: [.borderless],
                                      backing: .buffered, defer: false)
                window.appearance = NSAppearance(named: appearance)
                window.contentView = host
                host.setFrameSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(1))
                host.setFrameSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.5))
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("pickup-\(label)-\(name).png"))
            }
        }
    }
}
#endif
