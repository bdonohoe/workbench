#if os(macOS)
import AppKit
import Testing
@testable import BenchKit

@MainActor
struct StartingLoopTests {
    private let size = CGSize(width: 600, height: 92)

    @Test func bothLinesRunFromTheMarkToTheSendButton() {
        let (over, under) = StartingLoop.halves(of: size, cornerRadius: 18, inset: 1,
                                                from: CGPoint(x: 0, y: 40), to: CGPoint(x: 600, y: 60))
        for line in [over, under] {
            #expect(abs(line.point(at: 0).x - 1) < 0.5 && abs(line.point(at: 0).y - 40) < 0.5)
            #expect(abs(line.point(at: 1).x - 599) < 0.5 && abs(line.point(at: 1).y - 60) < 0.5)
        }
        // One goes along the top and the other along the bottom.
        #expect(Set([over.point(at: 0.5).y < 46, under.point(at: 0.5).y < 46]) == [true, false])
        // Together they're the whole border: a little under the square one.
        let around = over.length + under.length
        #expect(around < 2 * (598 + 90) && around > 2 * (598 + 90) - 40)
    }

    @Test func aMarkBesideACornerStillStartsOnTheBorder() {
        let (over, under) = StartingLoop.halves(of: size, cornerRadius: 18, inset: 1,
                                                from: CGPoint(x: 0, y: 8), to: CGPoint(x: 600, y: 85))
        #expect(over.points.first == under.points.first)
        #expect(over.points.last == under.points.last)
        #expect(over.length > 0 && under.length > 0)
    }

    @Test func theLineNeverClosesOnItsOwn() {
        #expect(StartingLoop.growth(at: 0) == 0)
        #expect(StartingLoop.growth(at: 1) < StartingLoop.growth(at: 2))
        #expect(StartingLoop.growth(at: 600) < 0.9)
    }
}
#endif
