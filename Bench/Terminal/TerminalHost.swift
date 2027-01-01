import AppKit
import BenchKit
import SwiftUI

/// Shows one session's terminal view. The view itself is owned by the
/// session, so switching tabs or projects just moves it in and out of this
/// container instead of recreating the shell.
struct TerminalHost: NSViewRepresentable {
    let session: TerminalSession
    /// The terminal's background, shown in the small inset around it.
    var background: NSColor?
    var cornerRadius: CGFloat = 0
    /// False while it's hidden under a chat, so it doesn't take the keys.
    var takesFocus = true

    func makeNSView(context: Context) -> ContainerView {
        let container = ContainerView()
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        container.layer?.cornerCurve = .continuous
        updateNSView(container, context: context)
        return container
    }

    func updateNSView(_ container: ContainerView, context: Context) {
        container.layer?.cornerRadius = cornerRadius
        container.layer?.backgroundColor = background?.cgColor
        // Keeps text clear of the rounded corners.
        container.inset = cornerRadius > 0 ? 4 : 0
        container.takesFocus = takesFocus
        container.show(session)
    }

    static func dismantleNSView(_ container: ContainerView, coordinator: ()) {
        container.show(nil)
    }

    final class ContainerView: NSView {
        private var current: TerminalSession?
        /// In a split, flips as you switch sides: the keyboard follows.
        var takesFocus = true {
            didSet {
                guard takesFocus != oldValue, let view = current?.view, view.superview === self else { return }
                if takesFocus {
                    focus(view)
                } else if view.window?.firstResponder === view {
                    view.window?.makeFirstResponder(nil)
                }
            }
        }
        var inset: CGFloat = 0 {
            didSet { if inset != oldValue { layoutTerminal() } }
        }

        /// A new window gives the keyboard to its first terminal on its
        /// own, which in a split may be the wrong side. Takes it back.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if takesFocus, window != nil, let view = current?.view, view.superview === self { focus(view) }
        }

        override func layout() {
            super.layout()
            layoutTerminal()
        }

        private func layoutTerminal() {
            // While SwiftUI measures, the container can be given an
            // infinite or absurd size for a moment. A frame made from that
            // turns into layout constraints with constants past Auto
            // Layout's limit, which with the panel open at a narrow width
            // crashed the window. Keep the last real frame instead.
            let target = bounds.insetBy(dx: inset, dy: inset)
            guard target.width.isFinite, target.height.isFinite,
                  target.width >= 0, target.height >= 0,
                  target.width < 100_000, target.height < 100_000 else { return }
            current?.view.frame = target
        }

        func show(_ session: TerminalSession?) {
            guard session !== current else { return }
            // Going from one pane to a split can show a session in a new
            // container before the old one lets go. Only let go of a view
            // that's still here.
            if let current, current.view.superview === self {
                current.isVisible = false
                current.view.removeFromSuperview()
            }
            current = session
            guard let session else { return }

            let view = session.view
            view.removeFromSuperview()
            // layout() places the view itself, so it needs no autoresizing
            // mask; translating one into constraints is what overflowed.
            view.autoresizingMask = []
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            layoutTerminal()
            session.isVisible = true
            if takesFocus { focus(view) }
        }

        private func focus(_ view: NSView) {
            DispatchQueue.main.async { [weak view] in
                guard let view, let window = view.window else { return }
                window.makeFirstResponder(view)
            }
        }
    }
}

/// Ghostty searches the live screen and scrollback on its own thread.
@Observable
final class TerminalSearch {
    var visible = false
    var query = ""
    var total: Int?
    var selected: Int?

    var count: String {
        guard !query.isEmpty, let total else { return "" }
        guard total > 0 else { return "No matches" }
        guard let selected, selected < total else { return total == 1 ? "1 match" : "\(total) matches" }
        return "\(selected + 1) of \(total)"
    }
}

struct TerminalFind: ViewModifier {
    let view: TerminalSurfaceView
    var enabled = true
    @FocusState private var focused: Bool
    private var search: TerminalSearch { view.search }

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topTrailing) {
                if enabled && search.visible { bar }
            }
            .onFind(enabled ? [.find, .next, .previous, .useSelection] : [], perform: { perform($0) })
            .onChange(of: enabled) { if !enabled { dismiss() } }
            .onDisappear { dismiss() }
    }

    private func perform(_ command: FindCommand) {
        switch command {
        case .useSelection:
            guard let text = view.selectedTextForFind, !text.isEmpty else { return }
            if search.visible { update(text) } else { FindTarget.search(for: text) }
        case .next where search.visible, .previous where search.visible:
            step(forward: command == .next)
        case .find, .next, .previous:
            if !search.visible {
                search.query = ""
                search.visible = true
                update(NSPasteboard(name: .find).string(forType: .string) ?? "")
            }
            focused = true
        case .replace, .jumpToSelection: break
        }
    }

    private func update(_ text: String) {
        // The field writes its value again when it loses focus on close.
        // Sending it to Ghostty then would restart the search.
        // Ghostty doesn't resend match counts for an unchanged query.
        guard search.visible, text != search.query else { return }
        search.query = text
        search.total = nil
        search.selected = nil
        view.perform(binding: "search:\(text)")
        FindTarget.search(for: text)
    }

    private func step(forward: Bool) {
        guard !search.query.isEmpty else { return }
        view.perform(binding: forward ? "navigate_search:next" : "navigate_search:previous")
    }

    private func dismiss() {
        guard search.visible else { return }
        search.visible = false
        view.perform(binding: "end_search")
    }

    private func close() {
        dismiss()
        view.window?.makeFirstResponder(view)
    }

    private var bar: some View {
        HStack(spacing: 6) {
            BenchIcon("magnifyingglass")
            TextField("Find in terminal", text: Binding(get: { search.query }, set: { update($0) }))
                .textFieldStyle(.plain)
                .frame(minWidth: 60, maxWidth: 200)
                .focused($focused)
                .onSubmit { step(forward: true) }
                .onKeyPress(.return, phases: .down) { press in
                    guard press.modifiers.contains(.shift) else { return .ignored }
                    step(forward: false)
                    return .handled
                }
                .onExitCommand { close() }
            Text(search.count).monospacedDigit().foregroundStyle(.secondary)
                .accessibilityAddTraits(.updatesFrequently)
            // Ghostty orders matches newest first, so Next moves up.
            arrow("chevron.up", "Next match", forward: true)
            arrow("chevron.down", "Previous match", forward: false)
            Button("Done") { close() }.buttonStyle(.secondary(.small))
        }
        .font(.ui(size: 12))
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
        .padding(8)
    }

    private func arrow(_ icon: String, _ label: String, forward: Bool) -> some View {
        Button { step(forward: forward) } label: {
            BenchIcon(icon).frame(width: 20, height: 22).contentShape(Rectangle())
        }
        .buttonStyle(.borderlessIcon)
        .disabled(search.query.isEmpty || search.total == 0)
        .accessibilityLabel(label)
        .help(label)
    }
}
