import AppKit
import Observation
import SwiftUI
import BenchKit
import WebKit

// Browser tabs before macOS 26, which has no `WebPage` or `WebView`: the
// page is a `WKWebView`, and the tab has a find bar of its own in place
// of the find navigator. From 26 on none of this is used.

/// A browser tab's page before macOS 26, where there's no `WebPage`: a
/// `WKWebView`, and what the tab's header shows about it.
@Observable
final class LegacyWebPage: NSObject, WKNavigationDelegate, TabPage {
    private static let pageSchemes: Set<String> = ["http", "https", "file", "about", "blob", "data", "javascript"]

    @ObservationIgnored let webView: WKWebView
    private(set) var url: URL?
    private(set) var title = ""
    private(set) var isLoading = false
    private(set) var estimatedProgress = 0.0
    private(set) var hasOnlySecureContent = false
    private(set) var canGoBack = false
    private(set) var canGoForward = false

    @ObservationIgnored private let openInNewTab: (URL) -> Void
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    /// The page last asked for by `load`, and who to tell if it fails.
    /// The navigation `untilLoaded` is waiting on.
    @ObservationIgnored private var waiting: (navigation: WKNavigation, done: CheckedContinuation<Void, Error>)?

    init(configuration: WKWebViewConfiguration = WKWebViewConfiguration(), openInNewTab: @escaping (URL) -> Void) {
        self.openInNewTab = openInNewTab
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        // Inspect Element in the page's menu: these are often dev servers.
        webView.isInspectable = true
        watch(\.url)
        watch(\.title)
        watch(\.isLoading)
        watch(\.estimatedProgress)
        watch(\.hasOnlySecureContent)
        watch(\.canGoBack)
        watch(\.canGoForward)
    }

    /// Copies the web view's state over whenever this part of it changes.
    private func watch<Value>(_ keyPath: KeyPath<WKWebView, Value>) {
        observations.append(webView.observe(keyPath) { [weak self] _, _ in
            // WebKit changes these on the main thread.
            MainActor.assumeIsolated { self?.sync() }
        })
    }

    /// Only what changed is written, so views watching one value aren't
    /// redrawn for another.
    private func sync() {
        if url != webView.url { url = webView.url }
        let newTitle = webView.title ?? ""
        if title != newTitle { title = newTitle }
        if isLoading != webView.isLoading { isLoading = webView.isLoading }
        if estimatedProgress != webView.estimatedProgress { estimatedProgress = webView.estimatedProgress }
        if hasOnlySecureContent != webView.hasOnlySecureContent { hasOnlySecureContent = webView.hasOnlySecureContent }
        if canGoBack != webView.canGoBack { canGoBack = webView.canGoBack }
        if canGoForward != webView.canGoForward { canGoForward = webView.canGoForward }
    }

    func open(_ url: URL) {
        finishWaiting(throwing: URLError(.cancelled))
        webView.load(URLRequest(url: url))
    }

    func openAndWait(_ url: URL) async throws {
        try await untilLoaded(webView.load(URLRequest(url: url)))
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }

    func refresh() {
        finishWaiting(throwing: URLError(.cancelled))
        webView.reload()
    }

    func refreshAndWait() async throws {
        try await untilLoaded(webView.reload())
    }

    /// Shows `html`, and returns once it has loaded.
    func load(html: String, baseURL: URL?) async throws {
        try await untilLoaded(webView.loadHTMLString(html, baseURL: baseURL))
    }

    /// Waits for a navigation to finish. Throws if it fails, and a
    /// cancellation if another load replaces it.
    private func untilLoaded(_ navigation: WKNavigation?) async throws {
        finishWaiting(throwing: URLError(.cancelled))
        guard let navigation else { return }
        try await withCheckedThrowingContinuation { waiting = (navigation, $0) }
    }

    /// Ends the wait for `navigation`, or for whichever is waiting.
    private func finishWaiting(_ navigation: WKNavigation? = nil, throwing error: Error?) {
        guard let waiting, navigation == nil || waiting.navigation === navigation else { return }
        self.waiting = nil
        if let error { waiting.done.resume(throwing: error) } else { waiting.done.resume() }
    }
    func stopLoading() { webView.stopLoading() }

    func evaluate(_ script: String, arguments: [String: Any], contentWorld: WKContentWorld?) async throws -> Any? {
        try await webView.callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: contentWorld ?? .page)
    }

    /// A PNG, at 2x. Drawn from a PDF: a snapshot leaves out whatever is
    /// scrolled out of view.
    func picture(of rect: CGRect?, width: CGFloat) async throws -> Data {
        let configuration = WKPDFConfiguration()
        if let rect { configuration.rect = rect }
        guard let pdf = NSPDFImageRep(data: try await webView.pdf(configuration: configuration)), pdf.bounds.width > 0 else { throw PictureFailed() }
        let scale = 2 * width / pdf.bounds.width
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(pdf.bounds.width * scale), pixelsHigh: Int(pdf.bounds.height * scale),
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw PictureFailed() }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        pdf.draw(in: NSRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw PictureFailed() }
        return png
    }

    /// Where Find on Page stands: how many places the text appears, and
    /// which of them is the one shown (counting from 0).
    struct FindResult: Equatable {
        var count = 0
        var index = -1
    }

    /// Marks every place the text appears on the page and scrolls to the
    /// next (or previous) one, wrapping at the ends. An empty text clears
    /// the marks.
    ///
    /// The page does this itself, with a script: WebKit's own find only
    /// selects the match, and a selection doesn't show while the keys are
    /// in the find bar and not the page.
    func find(_ text: String, backwards: Bool = false) async -> FindResult {
        await withCheckedContinuation { done in
            webView.callAsyncJavaScript(Self.findScript, arguments: ["text": text, "backwards": backwards],
                                        in: nil, in: Self.findWorld) { result in
                var found = FindResult()
                if case .success(let value) = result, let answer = value as? [String: Any] {
                    found.count = answer["count"] as? Int ?? 0
                    found.index = answer["index"] as? Int ?? -1
                }
                done.resume(returning: found)
            }
        }
    }

    func clearFind() {
        webView.callAsyncJavaScript(Self.findScript, arguments: ["text": "", "backwards": false],
                                    in: nil, in: Self.findWorld, completionHandler: nil)
    }

    /// The find script's own corner of the page, so its bookkeeping and
    /// the page's scripts can't see each other.
    private static let findWorld = WKContentWorld.world(name: "WorkbenchFind")

    /// Finds `text` in the page's text and paints the matches with CSS
    /// highlights, which change nothing in the page itself. It keeps the
    /// matches between calls, so the same text again steps to the next.
    /// A match has to sit inside one run of text: one that crosses a
    /// change of style (half of it bold, say) isn't found.
    private static let findScript = """
        const state = window.__workbenchFind || (window.__workbenchFind = { text: null, ranges: [], index: -1 });
        const none = { count: 0, index: -1 };
        if (!window.CSS || !CSS.highlights || !document.body) { return none; }
        const clear = () => {
            CSS.highlights.delete('workbench-find');
            CSS.highlights.delete('workbench-find-current');
        };
        if (!text) {
            clear();
            state.text = null; state.ranges = []; state.index = -1;
            return none;
        }
        if (!state.sheet) {
            state.sheet = new CSSStyleSheet();
            state.sheet.replaceSync(
                '::highlight(workbench-find) { background-color: rgba(255, 214, 10, 0.45); }' +
                '::highlight(workbench-find-current) { background-color: rgb(255, 149, 0); color: black; }');
            document.adoptedStyleSheets = [...document.adoptedStyleSheets, state.sheet];
        }
        const stale = state.ranges.some(range => !range.startContainer.isConnected);
        if (text !== state.text || stale) {
            const needle = text.toLowerCase();
            const ranges = [];
            const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
                acceptNode(node) {
                    const parent = node.parentElement;
                    if (!parent || parent.closest('script, style, noscript, template')) { return NodeFilter.FILTER_REJECT; }
                    return NodeFilter.FILTER_ACCEPT;
                }
            });
            for (let node = walker.nextNode(); node && ranges.length < 2000; node = walker.nextNode()) {
                const hay = node.data.toLowerCase();
                // Lowercasing changes a few characters' length; skip those.
                if (hay.length !== node.data.length) { continue; }
                for (let at = hay.indexOf(needle); at !== -1 && ranges.length < 2000; at = hay.indexOf(needle, at + needle.length)) {
                    const range = new Range();
                    range.setStart(node, at);
                    range.setEnd(node, at + needle.length);
                    // Text that isn't drawn has no boxes.
                    if (range.getClientRects().length) { ranges.push(range); }
                }
            }
            state.text = text; state.ranges = ranges; state.index = -1;
        }
        const count = state.ranges.length;
        if (!count) { clear(); return none; }
        if (state.index < 0) {
            state.index = backwards ? count - 1 : 0;
        } else {
            state.index = (state.index + (backwards ? -1 : 1) + count) % count;
        }
        const current = state.ranges[state.index];
        CSS.highlights.set('workbench-find', new Highlight(...state.ranges));
        const mark = new Highlight(current);
        mark.priority = 1;
        CSS.highlights.set('workbench-find-current', mark);
        const box = current.getBoundingClientRect();
        if (box.top < 0 || box.bottom > window.innerHeight || box.left < 0 || box.right > window.innerWidth) {
            current.startContainer.parentElement.scrollIntoView({ block: 'center', inline: 'nearest' });
        }
        return { count: count, index: state.index };
        """

    // MARK: WKNavigationDelegate

    /// Where a browser tab's links go: pages stay in the tab, a link that
    /// asks for a new window gets a new tab, and anything that isn't a web
    /// page (mail, another app's links) goes to the app that handles it.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .allow }
        if let scheme = url.scheme?.lowercased(), !Self.pageSchemes.contains(scheme) {
            NSWorkspace.shared.open(url)
            return .cancel
        }
        // No frame to load into: target="_blank", or a script's window.open.
        if navigationAction.targetFrame == nil {
            openInNewTab(url)
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishWaiting(navigation, throwing: nil)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        fail(navigation, error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        fail(navigation, error)
    }

    private func fail(_ navigation: WKNavigation?, _ error: Error) {
        finishWaiting(navigation, throwing: error)
    }

    struct PictureFailed: LocalizedError {
        var errorDescription: String? { "Workbench couldn't take a picture of the page." }
    }
}

/// Shows a tab's web view. The view belongs to the page, not to this, so
/// it's the same one (same scroll position, same history) each time the
/// tab comes back on screen.
struct LegacyWebView: NSViewRepresentable {
    let page: LegacyWebPage

    func makeNSView(context: Context) -> Container {
        let container = Container()
        attach(to: container)
        return container
    }

    func updateNSView(_ container: Container, context: Context) {
        attach(to: container)
    }

    private func attach(to container: Container) {
        let webView = page.webView
        guard webView.superview !== container else { return }
        container.subviews.forEach { $0.removeFromSuperview() }
        webView.autoresizingMask = []
        container.addSubview(webView)
        container.fit()
    }

    /// Keeps the web view filling it, but only once it has a size of its
    /// own. A container starts out empty, and sizing the page to nothing
    /// and back would tell it the window had been resized.
    final class Container: NSView {
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            fit()
        }

        override func layout() {
            super.layout()
            fit()
        }

        func fit() {
            guard !bounds.isEmpty else { return }
            for view in subviews where view.frame != bounds { view.frame = bounds }
        }
    }
}


/// A tab's page before macOS 26, with its find bar: Return for the next
/// match, Shift-Return for the one before, Escape to close.
struct LegacyPageView: View {
    @Environment(PreviewPages.self) private var previews
    let page: LegacyWebPage
    let tabID: UUID
    @Binding var finding: Bool
    @State private var findText = ""
    /// What the last search found. Nil until one is made, and again
    /// when the text changes.
    @State private var findResult: LegacyWebPage.FindResult?
    @FocusState private var findFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if finding {
                findBar
                Divider()
            }
            LegacyWebView(page: page)
        }
        .onChange(of: finding) { _, finding in
            if finding { findFocused = true }
        }
        .onChange(of: previews.findRequest) { _, request in
            guard let request, request.tab == tabID else { return }
            // Next and Previous with nothing to look for open the bar.
            if request.step == .show || !finding || findText.isEmpty {
                finding = true
                findFocused = true
            } else {
                find(backwards: request.step == .previous)
            }
        }
    }

    private var findBar: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass")
                .font(.ui(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
            TextField("Find on page", text: $findText)
                .textFieldStyle(.plain)
                .font(.ui(size: 12))
                .focused($findFocused)
                .onSubmit { find(backwards: NSEvent.modifierFlags.contains(.shift)) }
                .onExitCommand(perform: stopFinding)
                .onChange(of: findText) { findResult = nil }
            if let findResult {
                Text(findResult.count == 0 ? "Not found" : "\(findResult.index + 1) of \(findResult.count)")
                    .font(.ui(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            button("chevron.up", help: "Previous match (⇧↩)") { find(backwards: true) }
            button("chevron.down", help: "Next match (↩)") { find(backwards: false) }
            Button("Done", action: stopFinding)
                .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .onAppear { findFocused = true }
    }

    private func button(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(benchSymbol: symbol)
                .font(.ui(size: 12, weight: .medium))
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(findText.isEmpty)
        .help(help)
    }

    private func find(backwards: Bool) {
        let text = findText
        guard !text.isEmpty else { return }
        Task {
            let found = await page.find(text, backwards: backwards)
            if text == findText, finding { findResult = found }
        }
    }

    private func stopFinding() {
        finding = false
        findResult = nil
        page.clearFind()
        // The keys go back to the page, as they do when Safari's bar closes.
        page.webView.window?.makeFirstResponder(page.webView)
    }
}

extension PreviewPages {
    /// A Find command from the menu, for a tab's page (see FindCommands).
    /// The count makes each one new, as for the address.
    struct FindRequest: Equatable {
        enum Step { case show, next, previous }
        var tab: UUID
        var step: Step
        var count: Int
    }

    func find(_ step: FindRequest.Step, in tabID: UUID) {
        findRequest = FindRequest(tab: tabID, step: step, count: (findRequest?.count ?? 0) + 1)
    }
}

extension PageConsole {
    func attach(to configuration: WKWebViewConfiguration) {
        configuration.userContentController.add(self, name: Self.handlerName)
        configuration.userContentController.addUserScript(
            WKUserScript(source: Self.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }
}

extension PageInputWatcher {
    func attach(to configuration: WKWebViewConfiguration) {
        configuration.userContentController.add(self, name: Self.handlerName)
        configuration.userContentController.addUserScript(
            WKUserScript(source: PageActions.inputScript, injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }
}
