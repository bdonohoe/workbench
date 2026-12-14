import BenchKit
import SwiftUI

/// One session: the conversation, what it's doing, and whatever it needs
/// from you in the message box's place.
struct SessionScreen: View {
    let mac: MacState
    let sessionID: UUID
    @Environment(AppModel.self) private var model
    @Environment(Router.self) private var router
    @Environment(AppLock.self) private var lock
    @Environment(\.companionPalette) private var palette
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var chat: ChatState?
    @State private var shown: ShownPicture?
    @State private var replyingInstead = false

    var body: some View {
        Group {
            if let (session, project) = mac.session(sessionID) {
                content(session, project)
            } else {
                EmptyMessage(symbol: "bubble.left.and.exclamationmark.bubble.right", title: "This session is closed",
                             detail: "It was closed on the Mac. Its conversation is in Past sessions.")
            }
        }
        // A comfortable line length on iPad and the inner Duo screen.
        .frame(maxWidth: 820)
        .frame(maxWidth: .infinity)
        .canvas()
        // On iPad the sidebar stays; on iPhone the tab bar steps aside.
        .toolbar(sizeClass == .compact ? .hidden : .automatic, for: .tabBar)
        .onAppear { chat = mac.open(chat: sessionID) }
        .onDisappear { mac.close(chat: sessionID) }
        .overlay {
            if let shown {
                PictureViewer(shown) { self.shown = nil }
                    .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private func content(_ session: CompanionSession, _ project: CompanionProject) -> some View {
        VStack(spacing: 0) {
            if let items = session.checklist, !items.isEmpty {
                ChecklistStrip(items: items, session: session)
            } else if let agents = session.agents, !agents.isEmpty {
                AgentsStrip(agents: agents)
            }
            if let chat {
                ChatList(turns: chat.turns, liveID: session.activity == .working ? chat.turns.last?.id : nil,
                         environment: environment(project), hasMore: chat.hasMore, anchor: chat.anchor,
                         footer: footer(session, chat: chat),
                         onTop: { mac.loadEarlier(in: sessionID) },
                         onAnchor: { anchor in
                             chat.anchor = anchor
                             mac.database.save(anchor: anchor, in: sessionID)
                         })
                    .overlay {
                        if chat.messages.isEmpty {
                            if mac.isConnected && !chat.isCurrent {
                                ProgressView()
                            } else if chat.isCurrent || !mac.isConnected {
                                EmptyMessage(symbol: "text.bubble", title: mac.isConnected ? "No messages yet" : "Nothing saved yet",
                                             detail: mac.isConnected ? nil : "This conversation loads when \(mac.name) is back.")
                            }
                        }
                    }
            }
        }
        .safeAreaInset(edge: .bottom) {
            bottom(session, project)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { SessionTitle(session: session, project: project) }
            ToolbarItem(placement: .topBarTrailing) {
                SessionMenu(mac: mac, session: session, project: project)
            }
        }
        .sensoryFeedback(.warning, trigger: session.activity == .waiting) { old, new in new && !old }
    }

    private func environment(_ project: CompanionProject) -> ChatEnvironment {
        ChatEnvironment(
            palette: palette,
            showPicture: { picture in withAnimation { shown = picture } },
            loadFullImage: { [mac] image in await mac.fullImage(image) },
            openStepFile: { [router, mac] path in router.open(.file(mac: mac.id, project: project.id, path: path)) },
            agentStatuses: Dictionary((mac.session(sessionID)?.0.agents ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }))
    }

    /// Replies sent from here that the conversation doesn't have yet.
    private func footer(_ session: CompanionSession, chat: ChatState) -> AnyView? {
        let sent = mac.deliveries(in: sessionID).filter { delivery in
            guard let text = delivery.text else { return false }
            if case .applied = delivery.state {
                // Shown until the conversation has it.
                return Date.now.timeIntervalSince(delivery.created) < 60 && !chat.messages.suffix(6).contains { $0.role == .user && $0.text == text }
            }
            return true
        }
        let side = mac.sideQuestions[sessionID]
        guard !sent.isEmpty || side != nil else { return nil }
        return AnyView(VStack(alignment: .trailing, spacing: 8) {
            ForEach(sent) { delivery in PendingReply(delivery: delivery) }
            if let side {
                SideQuestionCard(question: side, maxHeight: 260) {
                    mac.perform(.dismissSideQuestion(sessionID: sessionID, id: side.id))
                    mac.sideQuestions[sessionID] = nil
                }
            }
        }.environment(\.companionPalette, palette))
    }

    @ViewBuilder
    private func bottom(_ session: CompanionSession, _ project: CompanionProject) -> some View {
        let request = session.requestID
        let answered = request.flatMap { id in mac.deliveries(in: sessionID).last { $0.text == nil && $0.state != .applied && Date.now.timeIntervalSince($0.created) < 30 } }
        if let answered {
            Card { DeliveryLine(delivery: answered) }
        } else if let questions = session.questions, !questions.isEmpty, let request {
            QuestionCard(questions: questions, plan: PlanText.forApproval(questions, in: chat?.messages ?? []),
                         agentName: session.agentTitle, since: session.since) { answers in
                mac.perform(.answerQuestions(sessionID: sessionID, requestID: request, answers: answers), chat: sessionID)
            }
        } else if session.activity == .waiting, session.isAllowOrDeny, let request, !replyingInstead {
            PermissionCard(session: session, project: project, mac: mac, request: request) { replyingInstead = true }
        } else {
            Composer(mac: mac, session: session, project: project)
                .onDisappear { replyingInstead = false }
        }
    }
}

/// The title: the project, the session and what it's doing.
private struct SessionTitle: View {
    let session: CompanionSession
    let project: CompanionProject
    @Environment(\.companionPalette) private var palette

    var body: some View {
        VStack(spacing: 1) {
            Text(session.title).font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink).lineLimit(1)
            HStack(spacing: 5) {
                StateDot(activity: session.activity, size: 7)
                Text(status).foregroundStyle(palette.inkMuted).lineLimit(1)
                if let since = session.since, [.working, .remoteWorking, .waiting].contains(session.activity) {
                    ActiveTimer(since: since, activity: session.activity)
                }
                if let tokens = session.contextTokens, let window = session.contextWindow, window > 0 {
                    ContextRing(tokens: tokens, window: window)
                }
            }
            .font(.caption)
        }
        .accessibilityElement(children: .combine)
    }

    private var status: String {
        switch session.activity {
        case .working, .remoteWorking: session.isCompacting ? "Compacting" : (session.action ?? "Working")
        case .waiting, .attention: "Needs you"
        case .done: "Done"
        case .idle: project.name
        }
    }
}

struct ContextRing: View {
    let tokens: Int
    let window: Int
    @Environment(\.companionPalette) private var palette

    var body: some View {
        let fraction = min(1, Double(tokens) / Double(max(1, window)))
        let color = fraction >= 0.85 ? DK.error : fraction >= 0.7 ? palette.waiting : palette.inkMuted
        ZStack {
            Circle().stroke(palette.inkMuted.opacity(0.25), lineWidth: 2)
            Circle().trim(from: 0, to: max(0.03, fraction)).stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round)).rotationEffect(.degrees(-90))
        }
        .frame(width: 11, height: 11)
        .accessibilityLabel("Context \(Int(fraction * 100)) percent full")
    }
}

private struct ChecklistStrip: View {
    let items: [ChecklistItem]
    let session: CompanionSession
    @AppStorage("next.checklistExpanded") private var expanded = false
    @Environment(\.companionPalette) private var palette

    var body: some View {
        let done = items.filter { $0.status == .completed }.count
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.snappy) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "checklist").foregroundStyle(palette.accent)
                    Text(items.first { $0.status == .inProgress }?.activeTitle ?? "\(done) of \(items.count) done")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink).lineLimit(1)
                    Spacer()
                    Text("\(done)/\(items.count)").font(.caption.monospacedDigit()).foregroundStyle(palette.inkMuted)
                    Image(systemName: "chevron.down").rotationEffect(.degrees(expanded ? 180 : 0)).font(.caption).foregroundStyle(palette.inkMuted)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                ChecklistRows(items: items, textSize: 15, spacing: 9)
            }
        }
        .padding(12)
        .background(palette.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(palette.hairline).frame(height: 1) }
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.7), trigger: done) { old, new in new > old }
    }
}

private struct AgentsStrip: View {
    let agents: [AgentStatus]
    @AppStorage("next.agentsExpanded") private var expanded = false
    @Environment(\.companionPalette) private var palette

    var body: some View {
        let running = agents.filter(\.isRunning)
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.snappy) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    if running.isEmpty { Image(systemName: "checkmark").foregroundStyle(palette.done) } else { ProgressView().controlSize(.small) }
                    Text(running.isEmpty ? (agents.count == 1 ? "Agent done" : "\(agents.count) agents done")
                         : running.count == 1 ? "1 agent working" : "\(running.count) agents working")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
                    Spacer()
                    Image(systemName: "chevron.down").rotationEffect(.degrees(expanded ? 180 : 0)).font(.caption).foregroundStyle(palette.inkMuted)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded { AgentStatusRows(agents: agents, textSize: 15, spacing: 10, usesPalette: true) }
        }
        .padding(12)
        .background(palette.surface)
        .overlay(alignment: .bottom) { Rectangle().fill(palette.hairline).frame(height: 1) }
    }
}

/// Claude asks to run something. The answer is bound to this request: if
/// it changes before the answer arrives, the Mac does nothing.
private struct PermissionCard: View {
    let session: CompanionSession
    let project: CompanionProject
    let mac: MacState
    let request: String
    let replyInstead: () -> Void
    @Environment(\.companionPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                StateDot(activity: .waiting)
                Text(session.question ?? "Claude wants to run this").font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
                Spacer()
                if let since = session.since { ActiveTimer(since: since, activity: .waiting).font(.footnote) }
            }
            if let command = session.command, !command.isEmpty {
                ScrollView {
                    Text(command).font(.system(.footnote, design: .monospaced)).foregroundStyle(palette.ink)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
                .fixedSize(horizontal: false, vertical: true)
                .padding(10)
                .background(palette.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            HStack(spacing: 10) {
                Button("Deny") { answer(false) }.buttonStyle(SecondaryButtonStyle()).keyboardShortcut(.escape, modifiers: [])
                Button("Allow") { answer(true) }.buttonStyle(PrimaryButtonStyle()).keyboardShortcut(.return, modifiers: [])
            }
            if session.canReply {
                Button("Reply instead", action: replyInstead)
                    .font(.footnote.weight(.medium)).foregroundStyle(palette.inkMuted)
                    .frame(maxWidth: .infinity)
                    .buttonStyle(.plain)
            }
        }
        .padding(16)
        .cardPlate(26)
        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(palette.hairline))
        .shadow(color: .black.opacity(0.15), radius: 14, y: 5)
    }

    private func answer(_ allow: Bool) {
        mac.perform(.answer(sessionID: session.id, requestID: request, allow: allow), chat: session.id)
        Haptics.tap()
    }
}

/// A reply on its way, until the conversation shows it.
private struct PendingReply: View {
    let delivery: Delivery
    @Environment(\.companionPalette) private var palette

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text(delivery.text ?? "")
                .padding(.horizontal, 14).padding(.vertical, 10)
                .foregroundStyle(palette.ink)
                .background(palette.raised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .opacity(delivery.state == .applied ? 1 : 0.7)
            DeliveryLine(delivery: delivery)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

/// Stop, the permission mode, and the rest, from the corner.
private struct SessionMenu: View {
    let mac: MacState
    let session: CompanionSession
    let project: CompanionProject
    @Environment(Router.self) private var router
    @Environment(AppLock.self) private var lock

    var body: some View {
        Menu {
            if session.activity == .working {
                Button(role: .destructive) { mac.perform(.interrupt(sessionID: session.id), chat: session.id) } label: {
                    Label("Stop", systemImage: "stop.circle")
                }
            }
            if project.isGit != false {
                Button { router.open(.changes(mac: mac.id, project: project.id)) } label: { Label("Changes", systemImage: "plusminus") }
            }
            Button { router.open(.files(mac: mac.id, project: project.id)) } label: { Label("Files", systemImage: "folder") }
            Button { router.open(.project(mac: mac.id, id: project.id)) } label: { Label(project.name, systemImage: "square.grid.2x2") }
            Menu {
                ForEach(PermissionMode.allCases, id: \.self) { mode in
                    Button {
                        Task {
                            if mode == .bypass, !(await lock.confirm("Turn on bypass mode")) { return }
                            mac.perform(.setPermissionMode(sessionID: session.id, mode: mode.rawValue), chat: session.id)
                        }
                    } label: {
                        if session.permissionMode == mode.rawValue { Label(mode.name, systemImage: "checkmark") } else { Text(mode.name) }
                    }
                }
            } label: { Label("Permission mode", systemImage: "hand.raised") }
            Button(role: .destructive) {
                mac.perform(.closeSession(projectID: project.id, sessionID: session.id))
            } label: { Label("Close session", systemImage: "xmark") }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("Session actions")
    }
}

extension MacState {
    /// The whole picture behind a preview, asked for when it's opened.
    func fullImage(_ image: TranscriptImage) async -> TranscriptImage? {
        if let full = images[image.id] { return full }
        ask(.image(imageID: image.id))
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(200))
            if let full = images[image.id] { return full }
        }
        return nil
    }
}
