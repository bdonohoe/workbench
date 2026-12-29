import AppKit
import Testing
@testable import Bench

/// Where Edit > Find goes.
@MainActor
struct FindTargetTests {
    private final class Owner {}

    @Test func onlyDoesWhatTheTabOffers() {
        let target = FindTarget(), owner = Owner()
        var asked: [FindCommand] = []
        target(.find)
        target.attach(owner, commands: [.find, .next]) { asked.append($0) }
        target(.find)
        target(.replace)
        #expect(asked == [.find])
        target.detach(owner)
        target(.next)
        #expect(asked == [.find])
        #expect(target.commands.isEmpty)
    }

    /// A file's source takes over from its preview before the preview goes.
    @Test func leavingLateDoesNotCutOffTheNextView() {
        let target = FindTarget(), old = Owner(), new = Owner()
        target.attach(old, commands: [.find]) { _ in }
        target.attach(new, commands: [.find, .replace]) { _ in }
        target.detach(old)
        #expect(target.commands == [.find, .replace])
    }

    @Test func removingLastEditorClearsCommands() async throws {
        let target = FindTarget()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        weak var editor: CodeTextContainer?
        autoreleasepool {
            let view = CodeTextContainer(source: LineNumberSource())
            view.findTarget = target
            window.contentView?.addSubview(view)
            editor = view
        }
        for _ in 0..<50 where target.commands.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        try #require(target.commands.contains(.find))
        autoreleasepool { editor?.removeFromSuperview() }
        for _ in 0..<50 where !target.commands.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(target.commands.isEmpty)
    }

    @Test func textStepsThroughItsMatches() async throws {
        let target = FindTarget()
        let text = CodeTextContainer(source: LineNumberSource())
        text.findTarget = target
        text.setText("needle one\nneedle two\n")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = text
        for _ in 0..<50 where target.commands.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        // Read only, so there's nothing to replace.
        #expect(target.commands == [.find, .next, .previous, .useSelection, .jumpToSelection])
        text.setEditable(true)
        for _ in 0..<50 where !target.commands.contains(.replace) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(target.commands.contains(.replace))

        text.textView.setSelectedRange(NSRange(location: 0, length: 6))
        target(.useSelection)
        target(.next)
        #expect(text.textView.selectedRange() == NSRange(location: 11, length: 6))
        target(.previous)
        #expect(text.textView.selectedRange() == NSRange(location: 0, length: 6))

        window.contentView = nil
        for _ in 0..<50 where !target.commands.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(target.commands.isEmpty)
    }
}

@MainActor
struct TerminalSearchTests {
    @Test func countTracksGhosttyUpdates() {
        let search = TerminalSearch()
        search.query = "needle"
        #expect(search.count.isEmpty)
        search.total = 0
        #expect(search.count == "No matches")
        search.total = 2
        #expect(search.count == "2 matches")
        search.selected = 0
        #expect(search.count == "1 of 2")
        search.selected = 1
        #expect(search.count == "2 of 2")
        // The total can change before Ghostty sends the new selection.
        search.total = 1
        #expect(search.count == "1 match")
        search.query = ""
        #expect(search.count.isEmpty)
    }
}
