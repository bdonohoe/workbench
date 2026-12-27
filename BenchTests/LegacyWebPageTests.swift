import AppKit
import Testing
import WebKit
@testable import Bench

/// The page browser tabs use before macOS 26, never on screen.
@MainActor
struct LegacyWebPageTests {
    private func page(_ html: String) async throws -> LegacyWebPage {
        let page = LegacyWebPage { _ in }
        try await page.load(html: html, baseURL: nil)
        return page
    }

    @Test func laysOutBeforeItsTabIsShown() async throws {
        let width = try await page("<p>hi").callJavaScript("return window.innerWidth") as? Double
        #expect(width == Double(PageControl.offscreenSize.width))
    }

    /// Taller than one PDF page.
    @Test func aFullPictureReachesTheBottom() async throws {
        let page = try await page("""
        <body style="margin:0"><div style="height:15000px;background:#f00"></div><div style="height:15000px;background:#00f"></div>
        """)
        let bitmap = try #require(NSBitmapImageRep(data: try await PageControl.picture(of: page, full: true)))
        #expect(abs(Double(bitmap.pixelsHigh) / Double(bitmap.pixelsWide) - 30000.0 / 1280) < 0.5)
        let x = bitmap.pixelsWide / 2
        // Either side of where the colors meet, and the very end.
        for (part, red) in [(0.02, true), (0.48, true), (0.52, false), (0.98, false)] {
            let color = try #require(bitmap.colorAt(x: x, y: Int(Double(bitmap.pixelsHigh) * part)))
            #expect((color.redComponent > color.blueComponent) == red)
        }
    }

    /// The picture never arrives, so the page never finishes loading.
    @Test func aCancelledLoadStopsWaiting() async throws {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(Stall(), forURLScheme: "stall")
        let page = LegacyWebPage(configuration: configuration) { _ in }
        let load = Task { try await page.load(html: "<img src='stall://x'>", baseURL: nil) }
        try await Task.sleep(for: .milliseconds(300))
        load.cancel()
        await #expect(throws: CancellationError.self) { try await load.value }
    }
}

private final class Stall: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {}
    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}
