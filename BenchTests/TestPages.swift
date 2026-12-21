import Foundation
import WebKit
@testable import Bench

/// A page showing `html`, never on screen: WebKit's `WebPage` from macOS
/// 26, `LegacyWebPage` before.
@MainActor
func testPage(showing html: String, baseURL: URL, console: PageConsole? = nil) async throws -> any TabPage {
    if #available(macOS 26, *) {
        var configuration = WebPage.Configuration()
        console?.attach(to: &configuration)
        let page = WebPage(configuration: configuration)
        for try await _ in page.load(html: html, baseURL: baseURL) {}
        return page
    }
    let configuration = WKWebViewConfiguration()
    console?.attach(to: configuration)
    let page = LegacyWebPage(configuration: configuration) { _ in }
    try await page.load(html: html, baseURL: baseURL)
    return page
}
