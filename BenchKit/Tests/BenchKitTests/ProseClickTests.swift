#if os(macOS)
import AppKit
import Testing
@testable import BenchKit

/// A press on code in a reply is a click while the pointer stays close to
/// where it went down. A trackpad press nearly always moves it a little.
struct ProseClickTests {
    let start = NSPoint(x: 200, y: 80)

    @Test func aPressThatWobblesIsStillAClick() {
        #expect(ProseNSTextView.isClick(from: start, to: start))
        #expect(ProseNSTextView.isClick(from: start, to: NSPoint(x: 201, y: 80)))
        #expect(ProseNSTextView.isClick(from: start, to: NSPoint(x: 197.5, y: 82.5)))
    }

    @Test func aPressThatTravelsIsADrag() {
        #expect(!ProseNSTextView.isClick(from: start, to: NSPoint(x: 208, y: 80)))
        #expect(!ProseNSTextView.isClick(from: start, to: NSPoint(x: 196, y: 84)))
    }
}
#endif
