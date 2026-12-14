import BenchKit
import PhotosUI
import SwiftUI

struct ProjectIcon: View {
    let mac: MacState
    let project: CompanionProject
    var size: CGFloat = 36

    var body: some View {
        // The Mac's own icon, or the tile the Mac would draw for it.
        CompanionProjectIcon(project: project, icon: mac.icons[project.id], size: size, outlined: false)
            .accessibilityHidden(true)
    }
}

struct ProjectRow: View {
    let mac: MacState
    let project: CompanionProject
    @Environment(Router.self) private var router
    @Environment(\.companionPalette) private var palette

    var body: some View {
        Button {
            router.open(.project(mac: mac.id, id: project.id))
        } label: {
            HStack(spacing: 12) {
                ProjectIcon(mac: mac, project: project)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(project.name).font(.body.weight(.semibold)).foregroundStyle(palette.ink).lineLimit(1)
                        if project.activity != .idle { StateDot(activity: project.activity, size: 7) }
                    }
                    Text(subtitle).font(.caption).foregroundStyle(palette.inkMuted).lineLimit(1)
                }
                Spacer()
                if let pr = project.pullRequest { PullRequestBadge(pr: pr) }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(palette.inkMuted.opacity(0.5))
            }
            .padding(12)
            .cardPlate(DK.Radius.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { ProjectMenu(mac: mac, project: project) }
        .accessibilityElement(children: .combine)
    }

    private var subtitle: String {
        var parts: [String] = []
        if let branch = project.branch { parts.append(branch) }
        let working = project.sessions.filter { $0.activity == .working }.count
        let waiting = project.sessions.filter { $0.activity == .waiting }.count
        if waiting > 0 { parts.append("\(waiting) needs you") }
        if working > 0 { parts.append("\(working) working") }
        if parts.count < 2, !project.sessions.isEmpty, working + waiting == 0 {
            parts.append(project.sessions.count == 1 ? "1 session" : "\(project.sessions.count) sessions")
        }
        return parts.joined(separator: " · ")
    }
}

struct PullRequestBadge: View {
    let pr: CompanionPullRequest
    @Environment(\.companionPalette) private var palette

    var body: some View {
        let tint: Color = switch pr.checks {
        case .failing: DK.error
        case .passing: palette.done
        case .pending: palette.waiting
        default: palette.inkMuted
        }
        Pill(text: "#\(pr.number)", symbol: pr.state == .merged ? "arrow.triangle.merge" : "arrow.triangle.pull", tint: tint)
    }
}

/// Pin, rename, mark inactive and the rest, from a long press.
struct ProjectMenu: View {
    let mac: MacState
    let project: CompanionProject
    @Environment(Router.self) private var router

    var body: some View {
        Button {
            router.newTask = .init(mac: mac.id, project: project.id)
        } label: { Label("New session", systemImage: "plus.bubble") }
        let pinned = project.section == .pinned || project.isPinned == true
        Button {
            mac.perform(.pinProject(projectID: project.id, pinned: !pinned))
        } label: { Label(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin") }
        let inactive = project.section == .inactive
        Button {
            mac.perform(.setProjectActive(projectID: project.id, active: inactive))
        } label: { Label(inactive ? "Mark active" : "Mark inactive", systemImage: inactive ? "tray.and.arrow.up" : "tray.and.arrow.down") }
        if project.isGit == true {
            Button { router.open(.changes(mac: mac.id, project: project.id)) } label: { Label("Changes", systemImage: "plusminus") }
        }
        Button { router.open(.files(mac: mac.id, project: project.id)) } label: { Label("Files", systemImage: "folder") }
    }
}

/// A project: its sessions, what's changed, and everything else it has.
struct ProjectPage: View {
    let mac: MacState
    let projectID: UUID
    @Environment(Router.self) private var router
    @Environment(\.companionPalette) private var palette
    @State private var renaming = false
    @State private var newName = ""
    @State private var iconItem: PhotosPickerItem?

    var body: some View {
        if let project = mac.project(projectID) {
            ScrollView {
                VStack(alignment: .leading, spacing: DK.Space.m) {
                    HStack(spacing: 14) {
                        ProjectIcon(mac: mac, project: project, size: 52)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(project.name).font(DK.display(24)).foregroundStyle(palette.ink)
                            if let branch = project.branch {
                                Label(branch, systemImage: "arrow.triangle.branch").font(.subheadline).foregroundStyle(palette.inkMuted)
                            }
                        }
                    }
                    .padding(.top, 4)

                    if let pr = project.pullRequest {
                        Card {
                            HStack {
                                PullRequestBadge(pr: pr)
                                Text(pr.title).font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink).lineLimit(2)
                                Spacer()
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        if project.isGit != false {
                            Tile(symbol: "plusminus", title: "Changes", detail: changeDetail(project)) {
                                router.open(.changes(mac: mac.id, project: project.id))
                            }
                        }
                        Tile(symbol: "folder", title: "Files", detail: nil) { router.open(.files(mac: mac.id, project: project.id)) }
                        if mac.features.contains(CompanionFeature.artifacts) {
                            Tile(symbol: "sparkles.rectangle.stack", title: "Artifacts", detail: nil) {
                                router.open(.artifacts(mac: mac.id, project: project.id))
                            }
                        }
                    }

                    SectionTitle(title: "Sessions", count: project.sessions.count)
                    if project.sessions.isEmpty {
                        Text("No sessions open.").font(.subheadline).foregroundStyle(palette.inkMuted).padding(.horizontal, 4)
                    }
                    ForEach(project.sessions) { session in
                        SessionRow(ref: SessionRef(mac: mac.id, macName: mac.name, project: project, session: session))
                    }
                    Button {
                        router.newTask = .init(mac: mac.id, project: project.id)
                    } label: {
                        Label("New session", systemImage: "plus").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    Button {
                        router.open(.pastSessions(mac: mac.id, project: project.id))
                    } label: {
                        Label("Past sessions", systemImage: "clock.arrow.circlepath").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryButtonStyle())

                    let worktrees = mac.snapshot.projects.filter { $0.parentID == project.id }
                    if !worktrees.isEmpty {
                        SectionTitle(title: "Agents", count: worktrees.count)
                        ForEach(worktrees) { ProjectRow(mac: mac, project: $0) }
                    }

                    if let shortcuts = project.shortcuts, !shortcuts.isEmpty {
                        SectionTitle(title: "Shortcuts")
                        ForEach(shortcuts, id: \.id) { shortcut in
                            HStack {
                                Text(shortcut.name).foregroundStyle(palette.ink)
                                Spacer()
                                Button(shortcut.isRunning ? "Stop" : "Run") {
                                    mac.perform(shortcut.isRunning ? .stopShortcut(projectID: project.id, shortcutID: shortcut.id)
                                                                           : .runShortcut(projectID: project.id, shortcutID: shortcut.id))
                                }
                                .buttonStyle(.bordered)
                            }
                            .padding(12)
                            .cardPlate(DK.Radius.control)
                        }
                    }
                }
                .padding(.horizontal, DK.Space.l)
                .padding(.bottom, 24)
            }
            .canvas()
            .navigationTitle(project.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        ProjectMenu(mac: mac, project: project)
                        Button { newName = project.name; renaming = true } label: { Label("Rename", systemImage: "pencil") }
                        PhotosPicker(selection: $iconItem, matching: .images) { Label("Set icon", systemImage: "photo") }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
            .alert("Rename project", isPresented: $renaming) {
                TextField("Name", text: $newName)
                Button("Rename") { mac.perform(.renameProject(projectID: project.id, name: newName)) }
                Button("Cancel", role: .cancel) {}
            }
            .onChange(of: iconItem) { _, item in
                guard let item else { return }
                Task {
                    guard let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) else { return }
                    let small = image.preparingThumbnail(of: CGSize(width: 256, height: 256)) ?? image
                    mac.perform(.setProjectIcon(projectID: project.id, image: small.pngData(), fileExtension: "png"))
                }
            }
        } else {
            EmptyMessage(symbol: "folder.badge.questionmark", title: "This project is gone", detail: "It was removed on the Mac.")
        }
    }

    private func changeDetail(_ project: CompanionProject) -> String? {
        let added = project.uncommittedAdditions ?? 0, removed = project.uncommittedDeletions ?? 0
        return added + removed == 0 ? nil : "+\(added) −\(removed)"
    }
}

struct Tile: View {
    let symbol: String
    let title: String
    let detail: String?
    let action: () -> Void
    @Environment(\.companionPalette) private var palette

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: symbol).font(.title3).foregroundStyle(palette.accent)
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
                Text(detail ?? " ").font(.caption.monospacedDigit()).foregroundStyle(palette.inkMuted)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardPlate(DK.Radius.control)
        }
        .buttonStyle(.plain)
    }
}

struct PastSessionsScreen: View {
    let mac: MacState
    let projectID: UUID
    @Environment(Router.self) private var router
    @Environment(\.companionPalette) private var palette

    var body: some View {
        List {
            if let sessions = mac.pastSessions[projectID] {
                if sessions.isEmpty { Text("No past sessions.").foregroundStyle(palette.inkMuted) }
                ForEach(sessions, id: \.id) { past in
                    Button {
                        if let open = past.openTabID {
                            router.open(.session(mac: mac.id, id: open))
                        } else {
                            mac.perform(.resumeSession(projectID: projectID, sessionID: past.id))
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(past.title ?? past.firstPrompt ?? "Untitled").font(.body.weight(.semibold)).foregroundStyle(palette.ink).lineLimit(2)
                            Text(past.modified, format: .relative(presentation: .named)).font(.caption).foregroundStyle(palette.inkMuted)
                        }
                    }
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Past sessions")
        .onAppear { mac.ask(.pastSessions(projectID: projectID)) }
        .onChange(of: mac.started?.session) { _, session in
            if let session { router.open(.session(mac: mac.id, id: session)) }
        }
    }
}
