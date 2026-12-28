import AppKit
import SwiftUI
import WebKit

/// What Edit > Find can ask of the tab you're on.
enum FindCommand {
    case find, replace, next, previous, useSelection, jumpToSelection
}

/// Where Edit > Find goes for one tab. Whatever the tab shows says what
/// it can do; a tab that can't be searched says nothing, and the menu
/// items are off.
@Observable
final class FindTarget {
    private(set) var commands: Set<FindCommand> = []
    @ObservationIgnored private var perform: ((FindCommand) -> Void)?
    @ObservationIgnored private weak var owner: AnyObject?

    func attach(_ owner: AnyObject, commands: Set<FindCommand>, perform: @escaping (FindCommand) -> Void) {
        self.owner = owner
        self.perform = perform
        if self.commands != commands { self.commands = commands }
    }

    /// Does nothing once another view has taken over, as when a file goes
    /// from its preview to its source.
    func detach(_ owner: AnyObject) {
        guard self.owner === owner else { return }
        self.owner = nil
        perform = nil
        commands = []
    }

    func callAsFunction(_ command: FindCommand) {
        guard commands.contains(command) else { return }
        perform?(command)
    }

    /// Leaves text for the next search, here or in another app.
    static func search(for text: String) {
        guard !text.isEmpty else { return }
        let board = NSPasteboard(name: .find)
        board.clearContents()
        board.setString(text, forType: .string)
    }
}

extension EnvironmentValues {
    /// The tab this view is in, for Edit > Find.
    @Entry var findTarget: FindTarget?
}

extension FocusedValues {
    /// The tab with the keys, for Edit > Find.
    @Entry var findTarget: FindTarget?
}

extension View {
    /// Lets what's in this tab be searched from the Edit menu while the
    /// tab has the keys.
    func findableTab(isFocused: Bool = true) -> some View {
        modifier(FindableTab(isFocused: isFocused))
    }

    /// Answers Edit > Find for the tab this view is in.
    func onFind(_ commands: Set<FindCommand>, perform: @escaping (FindCommand) -> Void) -> some View {
        modifier(FindHandler(commands: commands, perform: perform))
    }
}

private struct FindableTab: ViewModifier {
    let isFocused: Bool
    @State private var target = FindTarget()

    func body(content: Content) -> some View {
        content
            .environment(\.findTarget, target)
            // Only the focused side of a split says anything.
            .background {
                if isFocused { Color.clear.focusedSceneValue(\.findTarget, target) }
            }
    }
}

private struct FindHandler: ViewModifier {
    private final class Owner {}
    private struct Request: Equatable {
        var command: FindCommand
        var count: Int
    }

    let commands: Set<FindCommand>
    let perform: (FindCommand) -> Void
    @Environment(\.findTarget) private var target
    @State private var owner = Owner()
    /// Goes through state so `perform` is the latest one, not the one from
    /// when the view appeared.
    @State private var request: Request?

    func body(content: Content) -> some View {
        content
            .onAppear(perform: attach)
            .onChange(of: commands) { attach() }
            .onDisappear { target?.detach(owner) }
            .onChange(of: request) { _, request in
                if let request { perform(request.command) }
            }
    }

    private func attach() {
        target?.attach(owner, commands: commands) { command in
            request = Request(command: command, count: (request?.count ?? 0) + 1)
        }
    }
}

/// Edit > Find. A view of its own so it follows the tab.
struct FindMenu: View {
    let target: FindTarget?

    var body: some View {
        Menu("Find") {
            item("Find…", .find).keyboardShortcut("f")
            item("Find and Replace…", .replace).keyboardShortcut("f", modifiers: [.command, .option])
            item("Find Next", .next).keyboardShortcut("g")
            item("Find Previous", .previous).keyboardShortcut("g", modifiers: [.command, .shift])
            item("Use Selection for Find", .useSelection).keyboardShortcut("e")
            // ⌘J, its usual shortcut, is Next Session Needing You.
            item("Jump to Selection", .jumpToSelection)
        }
    }

    private func item(_ title: String, _ command: FindCommand) -> some View {
        Button(title) { target?(command) }
            .disabled(target?.commands.contains(command) != true)
    }
}

/// Reaches the find bar WebKit puts over a page. SwiftUI can only open and
/// close it, but the bar takes the Mac's usual find actions.
final class WebFindBar {
    fileprivate weak var marker: NSView?

    /// False when the bar isn't open.
    func perform(_ action: NSTextFinder.Action) -> Bool {
        guard let marker, let root = marker.window?.contentView else { return false }
        let area = marker.convert(marker.bounds, to: nil)
        guard let bar = Self.bar(in: root, within: area) else { return false }
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        bar.perform(#selector(NSResponder.performTextFinderAction(_:)), with: sender)
        return true
    }

    /// The bar sits beside the web view it searches.
    private static func bar(in view: NSView, within area: NSRect) -> NSView? {
        if view.subviews.contains(where: { $0 is WKWebView }) {
            return view.subviews.first {
                guard $0.responds(to: #selector(NSResponder.performTextFinderAction(_:))) else { return false }
                let frame = $0.convert($0.bounds, to: nil)
                return area.contains(NSPoint(x: frame.midX, y: frame.midY))
            }
        }
        for child in view.subviews {
            if let bar = bar(in: child, within: area) { return bar }
        }
        return nil
    }
}

/// Goes behind a page to say where its find bar would be.
struct WebFindBarMarker: NSViewRepresentable {
    let bar: WebFindBar

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        bar.marker = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
