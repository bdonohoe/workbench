import ActivityKit
import AppIntents
import BenchKit
import SwiftUI
import WidgetKit

@main
struct NextWidgets: WidgetBundle {
    var body: some Widget {
        NeedsYouWidget()
        NextStatusWidget()
        NextDashboardActivity()
    }
}

// MARK: Needs you, with buttons

/// Sessions waiting on you, answerable right from the Home Screen.
struct NeedsYouWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "me.birchtree.BenchNext.needs-you", provider: NeedsYouProvider()) { entry in
            NeedsYouView(entry: entry)
                .containerBackground(for: .widget) { Color(red: 0.09, green: 0.10, blue: 0.12) }
        }
        .configurationDisplayName("Needs You")
        .description("Requests from your agents, with Allow and Deny.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

struct NeedsYouEntry: TimelineEntry {
    var date: Date
    var snapshot: GlanceSnapshot?
}

struct NeedsYouProvider: TimelineProvider {
    static let sample = GlanceSnapshot(items: [
        GlanceItem(mac: "", session: UUID(), project: "Website", title: "Pricing page", text: "npm run build",
                   requestID: "1", allowOrDeny: true, since: .now.addingTimeInterval(-120)),
        GlanceItem(mac: "", session: UUID(), project: "Field Notes", title: "Fix the export crash",
                   text: "What should an empty notebook export as?", requestID: "2", allowOrDeny: false),
    ], working: 1)

    func placeholder(in context: Context) -> NeedsYouEntry { NeedsYouEntry(date: .now, snapshot: Self.sample) }

    func getSnapshot(in context: Context, completion: @escaping (NeedsYouEntry) -> Void) {
        completion(NeedsYouEntry(date: .now, snapshot: context.isPreview ? Self.sample : (GlanceSnapshot.load() ?? Self.sample)))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NeedsYouEntry>) -> Void) {
        completion(Timeline(entries: [NeedsYouEntry(date: .now, snapshot: GlanceSnapshot.load())], policy: .never))
    }
}

private struct NeedsYouView: View {
    let entry: NeedsYouEntry
    @Environment(\.widgetFamily) private var family
    private let accent = Color(red: 0.47, green: 0.93, blue: 0.75)
    private let waiting = Color(red: 0.96, green: 0.70, blue: 0.20)

    var body: some View {
        let items = entry.snapshot?.items ?? []
        let shown = Array(items.prefix(family == .systemLarge ? 4 : 1))
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(items.isEmpty ? "Nothing needs you" : "Needs you").font(.headline).foregroundStyle(.white)
                Spacer()
                if let working = entry.snapshot?.working, working > 0 {
                    Text("\(working) working").font(.caption).foregroundStyle(.white.opacity(0.6))
                }
            }
            if items.isEmpty {
                Spacer()
                Text("Requests from your agents show up here.").font(.subheadline).foregroundStyle(.white.opacity(0.6))
                Spacer()
            } else {
                ForEach(shown) { item in row(item) }
                if items.count > shown.count {
                    Text("and \(items.count - shown.count) more").font(.caption).foregroundStyle(.white.opacity(0.6))
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func row(_ item: GlanceItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Link(destination: URL(string: "workbench-next://session/\(item.mac)/\(item.session.uuidString)")!) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Circle().fill(waiting).frame(width: 7, height: 7)
                        Text(item.project).font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.7))
                    }
                    Text(item.text).font(.subheadline).foregroundStyle(.white).lineLimit(2)
                }
            }
            if item.allowOrDeny, let request = item.requestID {
                HStack(spacing: 8) {
                    Button(intent: AnswerIntent(mac: item.mac, session: item.session, request: request, allow: false)) {
                        Text("Deny").frame(maxWidth: .infinity)
                    }
                    .tint(.white.opacity(0.2))
                    Button(intent: AnswerIntent(mac: item.mac, session: item.session, request: request, allow: true)) {
                        Text("Allow").frame(maxWidth: .infinity)
                    }
                    .tint(accent)
                    .foregroundStyle(.black)
                }
                .buttonStyle(.borderedProminent)
                .font(.subheadline.weight(.semibold))
            }
        }
    }
}

// MARK: Status, shared with the current app's look

struct NextStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "me.birchtree.BenchNext.status", provider: NextStatusProvider()) { entry in
            NextStatusView(entry: entry)
        }
        .configurationDisplayName("Sessions")
        .description("What needs you on your Macs, and what's working.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular])
    }
}

struct NextStatusEntry: TimelineEntry {
    var date: Date
    var snapshot: WidgetSnapshot?
    var isStale: Bool
}

struct NextStatusProvider: TimelineProvider {
    private static let sample = WidgetSnapshot(macName: "Mac Studio", state: .init(rows: [
        DashboardRow(id: UUID(), project: "Website", activity: "waiting", text: "Allow npm run build?"),
        DashboardRow(id: UUID(), project: "Recipes", activity: "working", text: "Adding a shopping list", stepsDone: 2, stepsTotal: 5),
    ], more: 0, working: 1, waiting: 1, done: 0))

    func placeholder(in context: Context) -> NextStatusEntry { NextStatusEntry(date: .now, snapshot: Self.sample, isStale: false) }

    func getSnapshot(in context: Context, completion: @escaping (NextStatusEntry) -> Void) {
        let saved = context.isPreview ? nil : WidgetSnapshot.load()
        completion(NextStatusEntry(date: .now, snapshot: saved ?? Self.sample, isStale: false))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<NextStatusEntry>) -> Void) {
        let now = Date.now
        guard let saved = WidgetSnapshot.load() else {
            return completion(Timeline(entries: [NextStatusEntry(date: now, snapshot: nil, isStale: false)], policy: .never))
        }
        var entries = [NextStatusEntry(date: now, snapshot: saved, isStale: saved.isStale(at: now))]
        let turnsStale = saved.savedAt.addingTimeInterval(WidgetSnapshot.staleAfter + 1)
        if turnsStale > now { entries.append(NextStatusEntry(date: turnsStale, snapshot: saved, isStale: true)) }
        completion(Timeline(entries: entries, policy: .never))
    }
}

private struct NextStatusView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var scheme
    let entry: NextStatusEntry

    var body: some View {
        let look = DashboardLook.widget(entry.snapshot, scheme: scheme)
        switch family {
        case .accessoryCircular:
            StatusCircular(state: entry.snapshot?.state)
                .containerBackground(for: .widget) { AccessoryWidgetBackground() }
        case .accessoryRectangular:
            StatusRectangular(snapshot: entry.snapshot, isStale: entry.isStale)
                .containerBackground(for: .widget) { Color.clear }
        default:
            Group {
                if let snapshot = entry.snapshot {
                    if family == .systemMedium {
                        StatusMedium(snapshot: snapshot, isStale: entry.isStale)
                    } else {
                        StatusSmall(snapshot: snapshot, isStale: entry.isStale)
                    }
                } else {
                    StatusEmpty(compact: family == .systemSmall)
                }
            }
            .environment(\.dashboardLook, look)
            .containerBackground(for: .widget) { look.background }
        }
    }
}

// MARK: Live Activity

struct NextDashboardActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DashboardAttributes.self) { context in
            NextLockScreen(context: context)
        } dynamicIsland: { context in
            let state = context.state
            let look = DashboardLook.island(context.attributes)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.bottom) {
                    DashboardIslandSummary(macName: context.attributes.macName, state: state, isStale: context.isStale)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 4)
                        .environment(\.dashboardLook, look)
                }
            } compactLeading: {
                Group {
                    if state.waiting > 0 {
                        DashboardCount(activity: "waiting", count: state.waiting)
                    } else {
                        DashboardCount(activity: "working", count: state.working)
                    }
                }
                .environment(\.dashboardLook, look)
            } compactTrailing: {
                Group {
                    if state.waiting > 0, state.working > 0 {
                        DashboardCount(activity: "working", count: state.working)
                    } else if state.waiting == 0, state.done > 0 {
                        DashboardCount(activity: "done", count: state.done)
                    }
                }
                .environment(\.dashboardLook, look)
            } minimal: {
                DashboardGlyph(activity: state.waiting > 0 ? "waiting" : state.working > 0 ? "working" : "done", size: 14)
                    .environment(\.dashboardLook, look)
            }
            .widgetURL(URL(string: "workbench-next://now"))
        }
    }
}

private struct NextLockScreen: View {
    let context: ActivityViewContext<DashboardAttributes>
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let look = DashboardLook.lockScreen(context.attributes, scheme: scheme)
        DashboardRoster(macName: context.attributes.macName, state: context.state, isStale: context.isStale)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .environment(\.dashboardLook, look)
            .activityBackgroundTint(look.background)
            .activitySystemActionForegroundColor(look.ink)
            .widgetURL(URL(string: "workbench-next://now"))
    }
}
