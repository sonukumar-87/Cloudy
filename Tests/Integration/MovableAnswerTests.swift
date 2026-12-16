#if SWIFT_PACKAGE
import AppKit
import SwiftUI
import Testing
import AssistantCore
@testable import DesktopAssistant

/// Pure geometry, in-memory callbacks and an unattached text host. These
/// checks never order a window, move a pointer or write to the pasteboard.
@MainActor struct MovableAnswerTests {
    private let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private let left = CGRect(x: -1680, y: -150, width: 1680, height: 1050)
    private let usable = CGRect(x: -1630, y: -100, width: 1630, height: 970)

    @Test func defaultPositionAndTightBounds() {
        let pages = AnswerPages(number: 0, count: 1)
        let size = AnswerPlacement.panelSize(text: CGSize(width: 85.2, height: 25.1),
                                             toolsWidth: pages.controlsWidth(canCopy: true), visible: usable)
        #expect(size == CGSize(width: 102, height: 70))
        let frame = AnswerPlacement().frame(size: size, screen: left, visible: usable)
        #expect(usable.contains(frame))
        #expect(frame.midX == usable.midX)
        let textTop = frame.maxY - AnswerPlacement.toolsHeight - AnswerPlacement.inset
        #expect(abs(textTop - (left.maxY - left.height * 0.29)) <= 0.5)
        #expect(AnswerPlacement.textWidth(screen: primary, visible: primary) == 670)
        #expect(AnswerPlacement.textWidth(screen: primary, visible: CGRect(x: 0, y: 0, width: 340, height: 350)) == 324)
    }

    @Test func dragThroughSeamPreservesGrabAndPinsDestination() {
        var placement = AnswerPlacement()
        let original = CGRect(x: 100, y: 300, width: 320, height: 100)
        let start = CGPoint(x: 130, y: 369)
        placement.begin(at: start, frame: original, desktop: usable.union(primary))
        placement.drag(to: CGPoint(x: 2600, y: 2500))
        let edge = placement.frame(size: original.size, screen: primary, visible: primary)
        #expect(edge.maxX == primary.maxX && edge.maxY == primary.maxY)
        placement.drag(to: CGPoint(x: -10, y: 400))
        let crossing = placement.frame(size: original.size, screen: primary, visible: primary)
        #expect(crossing.minX == -40 && crossing.minY == 331)
        #expect(crossing.intersects(left) && crossing.intersects(primary))
        let drop = CGPoint(x: -1060, y: 513)
        for _ in 0..<12 { placement.drag(to: drop) }
        let moving = placement.frame(size: original.size, screen: left, visible: usable)
        #expect(moving.origin == CGPoint(x: -1090, y: 444))
        #expect(AnswerPlacement.destination(at: drop, frames: [primary, left]) == 1)
        placement.finish(at: drop, visible: usable)
        #expect(!placement.isDragging)
        // A narrow final page and a long streamed page keep the same toolbar centre.
        for size in [original.size, CGSize(width: 686, height: 420), CGSize(width: 190, height: 72)] {
            let next = placement.frame(size: size, screen: left, visible: usable)
            #expect(next.midX == moving.midX && next.maxY == moving.maxY)
            #expect(usable.contains(next))
        }
        let moved = placement.frame(size: original.size, screen: left.offsetBy(dx: 200, dy: -100),
                                    visible: usable.offsetBy(dx: 200, dy: -100))
        #expect(moved == moving.offsetBy(dx: 200, dy: -100))
    }

    @Test func allEdgesClampWithoutLosingThePreferredAnchor() {
        var placement = AnswerPlacement()
        let original = CGRect(x: -830, y: 400, width: 200, height: 92)
        for x in [usable.minX - 150, usable.midX, usable.maxX + 150] {
            for y in [usable.minY - 120, usable.midY, usable.maxY + 120] {
                placement.begin(at: CGPoint(x: original.midX, y: original.maxY), frame: original)
                placement.finish(at: CGPoint(x: x, y: y), visible: usable)
                let small = placement.frame(size: original.size, screen: left, visible: usable)
                #expect(usable.contains(small))
                if x < usable.minX { #expect(small.minX == usable.minX) }
                if x > usable.maxX { #expect(small.maxX == usable.maxX) }
                if y < usable.minY { #expect(small.minY == usable.minY) }
                if y > usable.maxY { #expect(small.maxY == usable.maxY) }
                let huge = AnswerPlacement.panelSize(text: CGSize(width: 2500, height: 9000),
                                                     toolsWidth: 190, visible: usable)
                #expect(placement.frame(size: huge, screen: left, visible: usable) == usable)
                #expect(placement.frame(size: original.size, screen: left, visible: usable) == small)
            }
        }
    }

    @Test func destinationUsesPointerAndNearestDisplayInGaps() {
        let above = CGRect(x: 400, y: 1040, width: 1200, height: 800)
        let screens = [primary, left, above]
        #expect(AnswerPlacement.destination(at: CGPoint(x: 0, y: 200), frames: screens) == 0)
        #expect(AnswerPlacement.destination(at: CGPoint(x: -200, y: -80), frames: screens) == 1)
        #expect(AnswerPlacement.destination(at: CGPoint(x: 503, y: 1010), frames: screens) == 2)
        #expect(AnswerPlacement.destination(at: CGPoint(x: 503, y: 920), frames: screens) == 0)
        #expect(AnswerPlacement.destination(at: .zero, frames: []) == nil)
    }

    @Test func toolbarUsesSessionPagesAndCopiesTheWholeAnswer() {
        let ink = DisplayInk()
        let pages = ["First ", "second ", "third"]
        var deltas: [Int] = []
        var copied = ""
        var dismissals = 0
        ink.pageCount = pages.count
        ink.turnPage = { [weak ink] delta in
            deltas.append(delta)
            ink?.pageNumber += delta
        }
        ink.copyAnswer = { copied = pages.joined() }
        ink.dismiss = { dismissals += 1 }
        for delta in [-1, 0, 2, 1, 1, 1, -1] { ink.requestPage(delta) }
        #expect(deltas == [1, 1, -1])
        #expect(ink.pageNumber == 1)
        #expect(copied.isEmpty)
        ink.requestCopy()
        #expect(copied == "First second third")
        #expect(ink.pageNumber == 1 && dismissals == 0)
        ink.dismissAnswer()
        #expect(dismissals == 1 && !ink.visible)
        #expect(ink.pageNumber == 0 && ink.pageCount == 1)
        ink.hide()
        #expect(dismissals == 1)
        #expect(AnswerPages(number: -1, count: 0) == AnswerPages(number: 0, count: 1))
    }

    @Test func formattedTextWrapsAndShrinksAgain() {
        let host = NSHostingView(rootView: AnswerDocument(value: AttributedString()))
        host.sizingOptions = [.intrinsicContentSize]
        let first = ReplyFormatting.render("**Hello**")
        let small = AnswerDocument.fit(first, widthLimit: 240, in: host)
        #expect(small.width > 0 && small.width < 240 && small.height > 0)
        let long = ReplyFormatting.render(String(repeating: "One line of text. 👋\n", count: 40))
        let tall = AnswerDocument.fit(long, widthLimit: 150, in: host)
        #expect(tall.width <= 150 && tall.height > small.height * 10)
        let viewport = CGRect(x: -300, y: 110, width: 240, height: 320)
        let clipped = AnswerPlacement.panelSize(text: tall, toolsWidth: 190, visible: viewport)
        #expect(clipped.height == viewport.height)
        #expect(AnswerDocument.fit(first, widthLimit: 240, in: host) == small)
    }

    @Test func desktopTextHasNoOpaqueCard() throws {
        let view = AnswerDocument(value: ReplyFormatting.render("An **explanation**"), width: 420)
        let renderer = ImageRenderer(content: view.fixedSize())
        renderer.scale = 1
        let image = try #require(renderer.cgImage)
        let bitmap = NSBitmapImageRep(cgImage: image)
        var letters = 0
        var background = 0
        for y in stride(from: 0, to: image.height, by: 2) {
            for x in stride(from: 0, to: image.width, by: 2) {
                let alpha = bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0
                if x < 240 && alpha > 0.7 { letters += 1 }
                if x > 300 && alpha > 0.01 { background += 1 }
            }
        }
        #expect(letters > 30)
        #expect(background == 0)
    }
}
#endif
