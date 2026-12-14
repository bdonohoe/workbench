import BenchKit
import SwiftUI

/// The day: when each project worked and waited, plan usage with its pace,
/// and anything queued for a Mac that's asleep.
struct TodayView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.companionPalette) private var palette
    @State private var daysBack = 0
    @AppStorage("next.usageExpanded") private var usageExpanded = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DK.Space.m) {
                ForEach(model.macs) { mac in
                    if let usage = mac.planUsage {
                        SectionTitle(title: model.macs.count > 1 ? "Plan usage on \(mac.name)" : "Plan usage")
                        Card {
                            PlanUsageRow(usage: usage, expanded: usageExpanded, showsPace: true)
                                .onTapGesture { withAnimation { usageExpanded.toggle() } }
                        }
                    }
                }

                let queued = model.macs.flatMap { mac in mac.pendingCommands().map { (mac, $0) } }
                if !queued.isEmpty {
                    SectionTitle(title: "Waiting to send", count: queued.count)
                    ForEach(queued, id: \.1.id) { mac, command in
                        Card(padding: 12) {
                            HStack(spacing: 10) {
                                Image(systemName: "clock").foregroundStyle(palette.inkMuted)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(command.summary).font(.subheadline).foregroundStyle(palette.ink).lineLimit(2)
                                    Text("For \(mac.name)").font(.caption).foregroundStyle(palette.inkMuted)
                                }
                            }
                        }
                    }
                }

                HStack {
                    SectionTitle(title: dayTitle)
                    Spacer()
                    Button { daysBack = min(daysBack + 1, 6) } label: { Image(systemName: "chevron.left") }
                        .disabled(daysBack >= 6).accessibilityLabel("Earlier day")
                    Button { daysBack = max(daysBack - 1, 0) } label: { Image(systemName: "chevron.right") }
                        .disabled(daysBack == 0).accessibilityLabel("Later day")
                }
                ForEach(model.macs) { mac in
                    if let day = mac.day, day.daysBack == daysBack {
                        DayRows(day: day)
                    } else if mac.isConnected {
                        ProgressView().frame(maxWidth: .infinity).padding()
                    }
                }
            }
            .padding(.horizontal, DK.Space.l)
            .padding(.bottom, 24)
        }
        .canvas(forest: true)
        .navigationTitle("Today")
        .onAppear { watch() }
        .onChange(of: daysBack) { _, _ in watch() }
        .onDisappear { for mac in model.macs { mac.connection.session.send(.unwatchDay) } }
    }

    private var dayTitle: String {
        switch daysBack {
        case 0: "Today"
        case 1: "Yesterday"
        default: Calendar.current.date(byAdding: .day, value: -daysBack, to: .now)!.formatted(.dateTime.weekday(.wide))
        }
    }

    private func watch() {
        for mac in model.macs { mac.connection.session.send(.watchDay(daysBack: daysBack)) }
    }
}

/// Each project's working and waiting time across the day, as bars.
private struct DayRows: View {
    let day: CompanionDay
    @Environment(\.companionPalette) private var palette

    var body: some View {
        let rows = day.rows.filter { !$0.day.isEmpty }
        if rows.isEmpty {
            Text("Nothing ran this day.").font(.subheadline).foregroundStyle(palette.inkMuted).padding(.horizontal, 4)
        }
        let end = day.daysBack == 0 ? Date.now : day.start.addingTimeInterval(86_400)
        let first = rows.flatMap { $0.day.work + $0.day.waits }.map(\.start).min() ?? day.start
        let total = max(3600, end.timeIntervalSince(first))
        ForEach(rows) { row in
            Card(padding: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(row.name).font(.subheadline.weight(.semibold)).foregroundStyle(palette.ink)
                        if row.isWorking { StateDot(activity: .working, size: 7) }
                        if row.isWaiting { StateDot(activity: .waiting, size: 7) }
                        Spacer()
                        Text(Elapsed.text(row.day.workingTime)).font(.caption.monospacedDigit()).foregroundStyle(palette.inkMuted)
                    }
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            Capsule().fill(palette.raised)
                            ForEach(Array(row.day.work.enumerated()), id: \.offset) { _, span in
                                DayBar(span: span, color: palette.working, first: first, width: geometry.size.width)
                            }
                            ForEach(Array(row.day.waits.enumerated()), id: \.offset) { _, span in
                                DayBar(span: span, color: palette.waiting, first: first, width: geometry.size.width)
                            }
                        }
                    }
                    .frame(height: 8)
                    .environment(\.daySpan, total)
                    if row.day.linesAdded + row.day.linesRemoved > 0 {
                        LineCounts(additions: row.day.linesAdded, deletions: row.day.linesRemoved).font(.caption.monospacedDigit())
                    }
                }
            }
        }
    }
}

private struct DayBar: View {
    let span: DaySpan
    let color: Color
    let first: Date
    let width: CGFloat
    @Environment(\.daySpan) private var total

    var body: some View {
        let x = CGFloat(span.start.timeIntervalSince(first) / total) * width
        let w = max(2, CGFloat(span.end.timeIntervalSince(span.start) / total) * width)
        Capsule().fill(color).frame(width: w).offset(x: x)
    }
}

extension EnvironmentValues {
    @Entry var daySpan: TimeInterval = 86_400
}

extension SyncCommand {
    /// A line about it, for lists of what's waiting.
    var summary: String {
        switch body {
        case .answer(_, _, let allow): allow ? "Allow" : "Deny"
        case .answerQuestions: "An answer"
        case .message(let message):
            switch message {
            case .reply(_, let text), .replyWithAttachments(_, let text, _): text
            case .newClaudeTab(_, let prompt): prompt ?? "A new session"
            case .newAgent(_, let prompt, let branch, _, _): "\(prompt) (\(branch))"
            case .startTasks(let tasks): tasks.count == 1 ? "1 task" : "\(tasks.count) tasks"
            default: "An action"
            }
        }
    }
}
