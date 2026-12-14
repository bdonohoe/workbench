import BenchKit
import SwiftUI

/// The first screen: every project, laid out the way the Mac's sidebar
/// lays them out. Pinned and Active sit together on a raised tray, Recent
/// comes next in smaller rows, and Inactive folds away. A row takes the
/// color of what Claude is doing there and says what that is, so anything
/// working or waiting stands out without opening a thing.
struct HomeView: View {
    @Environment(AppModel.self) private var model
    @Environment(Router.self) private var router
    @Environment(\.companionPalette) private var palette

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: DK.Space.m) {
                StaleBanner()
                ForEach(model.macs) { mac in
                    if model.macs.count > 1 {
                        Text(mac.name).font(DK.display(22)).foregroundStyle(palette.ink).padding(.top, DK.Space.s)
                    }
                    MacSidebar(mac: mac)
                }
            }
            .padding(.horizontal, DK.Space.l)
            .padding(.bottom, 24)
        }
        .refreshable { for mac in model.macs { mac.connection.nudge() } }
        .canvas(forest: true)
        .navigationTitle("Projects")
        .navigationSubtitle(summary)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { router.newTask = .init() } label: { Image(systemName: "square.and.pencil") }
                    .accessibilityLabel("New task")
            }
        }
    }

    /// "2 need you · 1 working", or nothing when it's all quiet.
    private var summary: String {
        let sessions = model.allSessions.map(\.session.activity)
        let waiting = sessions.filter { $0 == .waiting || $0 == .attention }.count
        let working = sessions.filter { $0 == .working || $0 == .remoteWorking }.count
        var parts: [String] = []
        if waiting > 0 { parts.append(waiting == 1 ? "1 needs you" : "\(waiting) need you") }
        if working > 0 { parts.append("\(working) working") }
        return parts.joined(separator: " · ")
    }
}

/// One Mac's projects, in its sidebar's sections.
private struct MacSidebar: View {
    let mac: MacState
    @AppStorage("next.showsInactive") private var showsInactive = false
    @Environment(\.companionPalette) private var palette

    var body: some View {
        let snapshot = mac.snapshot
        let top = snapshot.topLevel
        if top.isEmpty {
            EmptyMessage(symbol: "folder", title: "No projects yet", detail: "Projects you add in Workbench on \(mac.name) show up here.")
        } else if let grouped = snapshot.grouped {
            let sections = grouped.sections.filter { !$0.projects.isEmpty }
            if !sections.isEmpty {
                Tray {
                    ForEach(sections) { section in
                        TrayLabel(title: section.group.name)
                        rows(section.projects)
                    }
                }
            }
            if !grouped.ungrouped.isEmpty {
                SectionTitle(title: "Ungrouped")
                rows(grouped.ungrouped, compact: true)
            }
        } else {
            let pinned = top.filter { ($0.section ?? .active) == .pinned }
            let active = top.filter { ($0.section ?? .active) == .active }
            let recent = top.filter { $0.section == .recent }
            let inactive = top.filter { $0.section == .inactive }
            if !pinned.isEmpty || !active.isEmpty {
                Tray {
                    if !pinned.isEmpty {
                        TrayLabel(title: "Pinned")
                        rows(pinned)
                    }
                    if !active.isEmpty {
                        TrayLabel(title: "Active")
                        rows(active)
                    }
                }
            }
            if !recent.isEmpty {
                SectionTitle(title: "Recent")
                rows(recent, compact: true)
            }
            if !inactive.isEmpty {
                // Folding Inactive away never hides something that's busy.
                let busy = inactive.filter { isBusy($0) }
                let quiet = inactive.filter { !isBusy($0) }
                Button {
                    withAnimation(.snappy) { showsInactive.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        SectionTitle(title: "Inactive", count: inactive.count)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.inkMuted)
                            .rotationEffect(.degrees(showsInactive ? 90 : 0))
                            .padding(.top, DK.Space.s)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(showsInactive ? "Showing" : "Hidden")
                rows(busy, compact: true)
                if showsInactive { rows(quiet, compact: true, dimmed: true) }
            }
        }
    }

    /// Each project, with its agents' worktrees right under it.
    private func rows(_ projects: [CompanionProject], compact: Bool = false, dimmed: Bool = false) -> some View {
        VStack(spacing: 4) {
            ForEach(projects) { project in
                HomeProjectRow(mac: mac, project: project, compact: compact)
                    .opacity(dimmed ? 0.7 : 1)
                ForEach(mac.snapshot.worktrees(of: project.id)) { worktree in
                    HomeProjectRow(mac: mac, project: worktree, compact: compact, isWorktree: true)
                        .opacity(dimmed ? 0.7 : 1)
                }
            }
        }
    }

    private func isBusy(_ project: CompanionProject) -> Bool {
        project.activity != .idle || mac.snapshot.worktrees(of: project.id).contains { $0.activity != .idle }
    }
}

/// The raised plate under Pinned and Active: what you're working on.
private struct Tray<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) { content }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardPlate(20)
    }
}

/// A section's name inside the tray.
private struct TrayLabel: View {
    let title: String
    @Environment(\.companionPalette) private var palette

    var body: some View {
        Text(title)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(palette.inkMuted)
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 2)
            .accessibilityAddTraits(.isHeader)
    }
}

/// A project in the list. Busy, the whole row takes its activity's color
/// and says what the session is doing, with a line for each other session
/// in the project. Quiet, it shows its branch and what's uncommitted.
struct HomeProjectRow: View {
    let mac: MacState
    let project: CompanionProject
    /// Recent and Inactive: a smaller icon and no status line while quiet.
    var compact = false
    /// An agent's worktree, set in under its project.
    var isWorktree = false
    @Environment(Router.self) private var router
    @Environment(\.companionPalette) private var palette

    var body: some View {
        let lead = project.leadSession
        let activity = lead?.activity ?? project.activity
        let quiet = compact && activity == .idle
        let iconSize: CGFloat = quiet ? 28 : 40
        VStack(alignment: .leading, spacing: 8) {
            Button {
                open(lead)
            } label: {
                HStack(alignment: quiet ? .center : .top, spacing: 12) {
                    icon(size: iconSize)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text(project.name)
                                .font(quiet ? .body : .body.weight(.semibold))
                                .foregroundStyle(palette.ink)
                                .lineLimit(1)
                            if let ticket = project.ticket { Pill(text: ticket.identifier) }
                            Spacer(minLength: 4)
                            if let pr = project.pullRequest { PullRequestBadge(pr: pr) }
                            if activity != .idle { ActivityMark(activity: activity, size: 16) }
                        }
                        .frame(minHeight: quiet ? nil : 22)
                        if !quiet { detail(lead, activity: activity) }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(spoken(lead, activity: activity))

            if let lead, lead.activity == .waiting || lead.activity == .attention {
                QuickAnswers(ref: ref(lead))
            }
            let others = project.sessions.filter { $0.id != lead?.id }
            if !others.isEmpty, !quiet {
                OtherSessions(mac: mac, project: project, sessions: others)
                    .padding(.leading, iconSize + 12)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, quiet ? 7 : 10)
        .padding(.leading, isWorktree ? 18 : 0)
        .background((palette.color(for: activity) ?? .clear).opacity(0.17),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contextMenu { ProjectMenu(mac: mac, project: project) }
        .animation(.snappy, value: activity)
    }

    @ViewBuilder
    private func icon(size: CGFloat) -> some View {
        if isWorktree {
            // As on the Mac: a branch in place of the project's icon.
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(palette.inkMuted)
                .frame(width: size, height: size)
                .background(palette.raised, in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
                .accessibilityHidden(true)
        } else {
            ProjectIcon(mac: mac, project: project, size: size)
        }
    }

    /// The lines under the name: work under way, a question, what just
    /// finished, or a quiet project's branch.
    @ViewBuilder
    private func detail(_ lead: CompanionSession?, activity: ActivityKind) -> some View {
        if let lead, activity != .idle {
            if !lead.title.isEmpty, lead.title != project.name {
                Text(lead.title).font(.subheadline.weight(.medium)).foregroundStyle(palette.ink.opacity(0.8)).lineLimit(1)
            }
            switch activity {
            case .working, .remoteWorking:
                timerLine(lead, words: lead.checklist?.current?.label ?? lead.action ?? lead.prompt ?? "Working", ink: palette.inkMuted)
                if let checklist = lead.checklist, !checklist.isEmpty {
                    ChecklistStepsBar(items: checklist, activity: activity).padding(.top, 3)
                }
            case .waiting, .attention:
                timerLine(lead, words: lead.question ?? "Needs you", ink: palette.ink, lines: lead.command == nil ? 3 : 1)
                if let command = lead.command {
                    Text(command).font(.system(.footnote, design: .monospaced)).foregroundStyle(palette.ink)
                        .lineLimit(3)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.surface.opacity(0.7), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .padding(.top, 3)
                }
            default:
                Text(lead.summary ?? "Finished").font(.subheadline).foregroundStyle(palette.inkMuted).lineLimit(2)
                if let at = lead.stoppedAt {
                    Text(at, format: .relative(presentation: .named)).font(.caption).foregroundStyle(palette.inkMuted.opacity(0.8))
                }
            }
        } else {
            HStack(spacing: 6) {
                if let branch = project.branch, !isWorktree || branch != project.name {
                    Label(branch, systemImage: "arrow.triangle.branch").labelStyle(.titleAndIcon).lineLimit(1)
                }
                let added = project.uncommittedAdditions ?? 0, removed = project.uncommittedDeletions ?? 0
                if added + removed > 0 {
                    LineCounts(additions: added, deletions: removed).font(.caption.monospacedDigit())
                }
            }
            .font(.caption)
            .foregroundStyle(palette.inkMuted)
        }
    }

    /// "4m 09s  Editing Theme.swift": how long, then what.
    private func timerLine(_ session: CompanionSession, words: String, ink: Color, lines: Int = 2) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let since = session.since { ActiveTimer(since: since, activity: session.activity) }
            Text(words).foregroundStyle(ink).lineLimit(lines)
        }
        .font(.subheadline)
    }

    private func ref(_ session: CompanionSession) -> SessionRef {
        SessionRef(mac: mac.id, macName: mac.name, project: project, session: session)
    }

    /// Like clicking a project on the Mac: straight to its conversation,
    /// with the project's page one step back. A project with nothing open
    /// shows its page.
    private func open(_ lead: CompanionSession?) {
        var routes: [Route] = [.project(mac: mac.id, id: project.id)]
        if let lead { routes.append(.session(mac: mac.id, id: lead.id)) }
        router.open(routes)
    }

    private func spoken(_ lead: CompanionSession?, activity: ActivityKind) -> String {
        var parts = [project.name]
        if activity != .idle { parts.append(CompanionPalette.label(for: activity)) }
        if let lead {
            switch activity {
            case .working, .remoteWorking: parts.append(lead.action ?? lead.prompt ?? "")
            case .waiting, .attention: parts.append(lead.question ?? "")
            case .done: parts.append(lead.summary ?? "")
            case .idle: break
            }
        }
        return parts.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// A line for each of a project's other sessions: its mark, what it's
/// about and how it stands. Each opens its own conversation.
private struct OtherSessions: View {
    let mac: MacState
    let project: CompanionProject
    let sessions: [CompanionSession]
    @Environment(Router.self) private var router
    @Environment(\.companionPalette) private var palette
    /// More than this and the rest are counted, not listed.
    private static let limit = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(sessions.sorted { $0.urgency < $1.urgency }.prefix(Self.limit)) { session in
                Button {
                    router.open([.project(mac: mac.id, id: project.id), .session(mac: mac.id, id: session.id)])
                } label: {
                    HStack(spacing: 8) {
                        ZStack {
                            if session.activity == .idle {
                                Circle().strokeBorder(palette.inkMuted.opacity(0.6), lineWidth: 1).frame(width: 7, height: 7)
                            } else {
                                ActivityMark(activity: session.activity, size: 12)
                            }
                        }
                        .frame(width: 14)
                        Text(session.title).foregroundStyle(palette.ink.opacity(0.85)).lineLimit(1)
                        Spacer(minLength: 4)
                        if session.activity == .working || session.activity == .remoteWorking, let since = session.since {
                            ActiveTimer(since: since, activity: session.activity)
                        } else {
                            Text(CompanionPalette.label(for: session.activity)).foregroundStyle(palette.inkMuted)
                        }
                    }
                    .font(.subheadline)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
            }
            if sessions.count > Self.limit {
                let more = sessions.count - Self.limit
                Text(more == 1 ? "1 more session" : "\(more) more sessions")
                    .font(.subheadline).foregroundStyle(palette.inkMuted.opacity(0.8))
                    .padding(.leading, 22)
                    .padding(.vertical, 3)
            }
        }
    }
}

extension CompanionSession {
    /// What needs you first, then what's working, then what's done.
    var urgency: Int {
        switch activity {
        case .waiting: 0
        case .attention: 1
        case .working, .remoteWorking: 2
        case .done: 3
        case .idle: 4
        }
    }
}

extension CompanionProject {
    /// The session that speaks for the project in a list: the most
    /// pressing one, and among equals the one that's been at it longest.
    var leadSession: CompanionSession? {
        sessions.min { a, b in
            if a.urgency != b.urgency { return a.urgency < b.urgency }
            return (a.since ?? .distantFuture) < (b.since ?? .distantFuture)
        }
    }
}
