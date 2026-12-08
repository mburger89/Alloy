import CoreGraphics
import Foundation
import Testing
@testable import AlloyKit

/// File > New Window opens each window down and to the right of the one that opened it, kept on the visible screen.
@Suite struct WindowCascadeTests {
    private let visible = CGRect(x: 0, y: 25, width: 1920, height: 1055)   // below the menu bar, bottom-left origin
    private let size = CGSize(width: 1200, height: 800)

    @Test func theNewWindowIsOffsetDownAndRightFromTheSource() {
        let source = CGRect(x: 100, y: 200, width: 1200, height: 800)
        let frame = WindowCascade.frame(size: size, cascadingFrom: source, visible: visible.insetBy(dx: 0, dy: -500))
        #expect(frame.minX == source.minX + WindowCascade.step)
        #expect(frame.maxY == source.maxY - WindowCascade.step)   // the top edge moves down
        #expect(frame.size == size)
    }

    @Test func aSuccessionOfWindowsNeverStacksExactly() {
        var source = CGRect(x: 100, y: 150, width: 1200, height: 800)
        var seen: [CGRect] = []
        for _ in 0..<6 {
            let next = WindowCascade.frame(size: size, cascadingFrom: source, visible: visible)
            #expect(!seen.contains(next))
            #expect(visible.contains(next))
            seen.append(next)
            source = next
        }
    }

    @Test func aWindowThatWouldRunOffTheRightOrBottomWrapsToTheVisibleTopLeft() {
        let nearRight = CGRect(x: 700, y: 200, width: 1200, height: 800)
        let wrappedRight = WindowCascade.frame(size: size, cascadingFrom: nearRight, visible: visible)
        #expect(wrappedRight.minX == visible.minX && wrappedRight.maxY == visible.maxY)
        let nearBottom = CGRect(x: 100, y: 30, width: 1200, height: 800)
        let wrappedBottom = WindowCascade.frame(size: size, cascadingFrom: nearBottom, visible: visible)
        #expect(wrappedBottom.minX == visible.minX && wrappedBottom.maxY == visible.maxY)
    }

    @Test func aSourceOffTheScreenIsClampedOntoIt() {
        let off = CGRect(x: -3000, y: 9000, width: 1200, height: 800)
        let frame = WindowCascade.frame(size: size, cascadingFrom: off, visible: visible)
        #expect(visible.contains(frame))
    }

    @Test func aWindowLargerThanTheScreenIsShrunkToIt() {
        let small = CGRect(x: 0, y: 0, width: 800, height: 600)
        let frame = WindowCascade.frame(size: CGSize(width: 3000, height: 2000), cascadingFrom: CGRect(x: 0, y: 0, width: 3000, height: 2000), visible: small)
        #expect(small.contains(frame))
    }

    @Test func theSourceFrameSurvivesTheEnvironment() {
        let frame = CGRect(x: -20.5, y: 40, width: 1200, height: 800)
        #expect(WindowCascade.source(in: WindowCascade.environment(from: frame)) == frame)
        #expect(WindowCascade.source(in: [:]) == nil)
        #expect(WindowCascade.source(in: [WindowCascade.environmentKey: "1,2,3"]) == nil)
        #expect(WindowCascade.source(in: [WindowCascade.environmentKey: "1,2,0,4"]) == nil)
        #expect(WindowCascade.source(in: [WindowCascade.environmentKey: "a,b,c,d"]) == nil)
    }
}
