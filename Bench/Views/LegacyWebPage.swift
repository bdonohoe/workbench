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
    /// The navigation `untilLoaded` is waiting on.
    @ObservationIgnored private var waiting: (navigation: WKNavigation, id: Int, done: CheckedContinuation<Void, Error>)?
    @ObservationIgnored private var waits = 0

    init(configuration: WKWebViewConfiguration = WKWebViewConfiguration(), openInNewTab: @escaping (URL) -> Void) {
        self.openInNewTab = openInNewTab
        // A page loaded before its tab is on screen needs a size to lay out in.
        webView = WKWebView(frame: CGRect(origin: .zero, size: PageControl.offscreenSize), configuration: configuration)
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
    /// cancellation if another load replaces it or the task is cancelled.
    private func untilLoaded(_ navigation: WKNavigation?) async throws {
        finishWaiting(throwing: URLError(.cancelled))
        guard let navigation else { return }
        waits += 1
        let id = waits
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiting = (navigation, id, $0) }
        } onCancel: {
            Task { @MainActor [weak self] in
                // Only this wait: a newer load isn't this task's to end.
                if self?.waiting?.id == id { self?.finishWaiting(throwing: CancellationError()) }
            }
        }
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

    /// A PNG, at 2x unless that's too tall to draw. Drawn from a PDF: a
    /// snapshot leaves out whatever is scrolled out of view.
    func picture(of rect: CGRect?, width: CGFloat) async throws -> Data {
        let configuration = WKPDFConfiguration()
        if let rect { configuration.rect = rect }
        let pdf = try await webView.pdf(configuration: configuration)
        // Drawing a long page takes a while, so not on the main thread.
        return try await Task.detached { try Self.png(ofPDF: pdf, width: width) }.value
    }

    /// The most pixels a picture is drawn with: 64 MB of bitmap.
    private nonisolated static let mostPixels: CGFloat = 16_000_000

    private nonisolated static func png(ofPDF data: Data, width: CGFloat) throws -> Data {
        guard let pdf = NSPDFImageRep(data: data), pdf.bounds.width > 0 else { throw PictureFailed() }
        // WebKit splits anything taller than 14,400 points into PDF pages.
        let pageWidth = pdf.bounds.width
        let heights = (0..<pdf.pageCount).map { pdf.currentPage = $0; return pdf.bounds.height }
        let height = heights.reduce(0, +)
        let scale = min(2 * width / pageWidth, 28_800 / height, (mostPixels / (pageWidth * height)).squareRoot())
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(pageWidth * scale), pixelsHigh: Int(height * scale),
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw PictureFailed() }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        var top = CGFloat(bitmap.pixelsHigh)
        for (page, height) in heights.enumerated() {
            pdf.currentPage = page
            top -= height * scale
            pdf.draw(in: NSRect(x: 0, y: top, width: CGFloat(bitmap.pixelsWide), height: height * scale))
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw PictureFailed() }
        return png
    }

    /// Selects the next (or previous) place the text appears and scrolls
    /// to it, wrapping at the ends. False when it isn't on the page.
    func find(_ text: String, backwards: Bool) async -> Bool {
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        return (try? await webView.find(text, configuration: configuration).matchFound) ?? false
    }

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

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishWaiting(throwing: PageQuit())
    }

    nonisolated struct PictureFailed: LocalizedError {
        var errorDescription: String? { "Workbench couldn't take a picture of the page." }
    }

    nonisolated struct PageQuit: LocalizedError {
        var errorDescription: String? { "The page stopped working while it was loading." }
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
    let page: LegacyWebPage
    @Binding var finding: Bool
    @State private var findText = ""
    @State private var notFound = false
    @FocusState private var findFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if finding {
                findBar
                Divider()
            }
            LegacyWebView(page: page)
        }
    }

    private var findBar: some View {
        HStack(spacing: 8) {
            TextField("Find on page", text: $findText)
                .textFieldStyle(.plain)
                .font(.ui(size: 12))
                .focused($findFocused)
                .onSubmit { find(backwards: NSEvent.modifierFlags.contains(.shift)) }
                .onExitCommand(perform: stopFinding)
                .onChange(of: findText) { notFound = false }
            if notFound {
                Text("Not found")
                    .font(.ui(size: 11))
                    .foregroundStyle(.secondary)
            }
            Button("Previous") { find(backwards: true) }
                .disabled(findText.isEmpty)
            Button("Next") { find(backwards: false) }
                .disabled(findText.isEmpty)
            Button("Done", action: stopFinding)
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .frame(height: 30)
        .onAppear { findFocused = true }
    }

    private func find(backwards: Bool) {
        let text = findText
        guard !text.isEmpty else { return }
        Task {
            let found = await page.find(text, backwards: backwards)
            if text == findText { notFound = !found }
        }
    }

    private func stopFinding() {
        finding = false
        notFound = false
        // The keys go back to the page, as they do when Safari's bar closes.
        page.webView.window?.makeFirstResponder(page.webView)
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
