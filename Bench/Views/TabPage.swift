import Foundation
import WebKit

/// What a browser tab needs of its page. From macOS 26 that's WebKit's
/// `WebPage`; before, it's `LegacyWebPage`, built on `WKWebView`.
@MainActor
protocol TabPage: AnyObject {
    var url: URL? { get }
    var title: String { get }
    var isLoading: Bool { get }
    var estimatedProgress: Double { get }
    var hasOnlySecureContent: Bool { get }
    var canGoBack: Bool { get }
    var canGoForward: Bool { get }

    func goBack()
    func goForward()
    func stopLoading()

    /// Starts going to an address.
    func open(_ url: URL)
    /// Goes to an address, and returns once it has loaded. Throws why it
    /// didn't, if it doesn't.
    func openAndWait(_ url: URL) async throws
    /// Starts loading the page again.
    func refresh()
    /// Loads the page again, and returns once it has.
    func refreshAndWait() async throws
    /// Runs a script in the page as the body of a function taking
    /// `arguments`, and returns its result.
    func evaluate(_ script: String, arguments: [String: Any], contentWorld: WKContentWorld?) async throws -> Any?
    /// `region` of the page (all of it when nil) as an image `width`
    /// points wide.
    func picture(of region: CGRect?, width: CGFloat) async throws -> Data
}

extension TabPage {
    func callJavaScript(_ script: String, arguments: [String: Any] = [:], contentWorld: WKContentWorld? = nil) async throws -> Any? {
        try await evaluate(script, arguments: arguments, contentWorld: contentWorld)
    }
}

@available(macOS 26, *)
extension WebPage: TabPage {
    func open(_ url: URL) {
        load(URLRequest(url: url))
    }

    func openAndWait(_ url: URL) async throws {
        do {
            for try await _ in load(URLRequest(url: url)) {}
        } catch WebPage.NavigationError.failedProvisionalNavigation(let underlying) {
            throw underlying
        }
    }

    func refresh() {
        reload()
    }

    func refreshAndWait() async throws {
        for try await _ in reload() {}
    }

    func evaluate(_ script: String, arguments: [String: Any], contentWorld: WKContentWorld?) async throws -> Any? {
        try await callJavaScript(script, arguments: arguments, in: nil, contentWorld: contentWorld)
    }

    func picture(of region: CGRect?, width: CGFloat) async throws -> Data {
        try await exported(as: .image(region: region.map { .rect($0) } ?? .contents, snapshotWidth: width))
    }
}
