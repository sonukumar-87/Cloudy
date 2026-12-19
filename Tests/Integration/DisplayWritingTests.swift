#if SWIFT_PACKAGE
import AppKit
import SwiftUI
import Testing
import AssistantCore
@testable import DesktopAssistant

/// Synthetic frame times and unattached text hosts only. No window ordering,
/// display link, sleep, accessibility setting changes or pasteboard access.
@MainActor struct DisplayWritingTests {
    private let single = AnswerPages(number: 0, count: 1)

    @Test func startsLegiblyAndAdvancesSmoothlyInReadingOrder() {
        let writing = AnswerWriting()
        let value = AttributedString("Cloudy")
        writing.present(value, replacing: nil, pages: single, motion: true, now: 0)
        let duration = writing.frame.duration
        #expect(writing.isWriting)
        #expect(duration > AnswerWritingFrame.feather && duration < 1.1)
        #expect(writing.frame.opacity(at: 0, count: 6) == 1)
        #expect(writing.frame.opacity(at: 5, count: 6) == 0)

        var previous = Array(repeating: 0.0, count: 6)
        var sawPartial = false
        for step in 1...60 {
            writing.advance(to: duration * Double(step) / 60)
            let row = (0..<6).map { writing.frame.opacity(at: $0, count: 6) }
            for i in row.indices {
                #expect(row[i] >= previous[i] && row[i] <= 1)
                if i > 0 { #expect(row[i - 1] >= row[i]) }
                if row[i] > 0 && row[i] < 1 { sawPartial = true }
            }
            previous = row
        }
        #expect(sawPartial)
        writing.advance(to: duration + 1)
        #expect(!writing.isWriting)
        #expect(writing.frame == .complete)
        #expect(writing.frame.opacity(at: 5, count: 6) == 1)
    }

    @Test func duplicatePresentationAndStaleFramesNeverRewind() {
        let writing = AnswerWriting()
        let text = ReplyFormatting.render("This is **already** appearing.")
        writing.present(text, replacing: nil, pages: single, motion: true, now: 12)
        writing.advance(to: 12.1)
        let partial = writing.frame
        #expect(partial.elapsed > 0)
        writing.present(text, replacing: text, pages: single, motion: true, now: 12.2)
        writing.advance(to: 12.05)
        #expect(writing.frame == partial)
        writing.advance(to: 15)
        writing.present(text, replacing: text, pages: single, motion: true, now: 16)
        #expect(writing.frame == .complete)
    }

    @Test func streamsEditsAndReplacementsDoNotBlinkOrReplay() {
        let original = ReplyFormatting.render("Try **this**")
        for text in ["Try **this** next", "Try this", "Try", "A different answer."] {
            let writing = AnswerWriting()
            writing.present(original, replacing: nil, pages: single, motion: true, now: 1)
            writing.advance(to: 1.04)
            #expect(writing.isWriting)
            let next = ReplyFormatting.render(text)
            writing.present(next, replacing: original, pages: single, motion: true, now: 1.05)
            #expect(!writing.isWriting)
            writing.advance(to: 1.06)
            #expect(writing.frame == .complete)
        }
    }

    @Test func cancellationAndReducedMotionSettleImmediately() {
        let writing = AnswerWriting()
        let text = AttributedString("An answer")
        writing.present(text, replacing: nil, pages: single, motion: false, now: 0)
        #expect(!writing.isWriting)
        writing.present(text, replacing: nil, pages: single, motion: true, now: 1)
        writing.advance(to: 1.04)
        writing.present(text, replacing: text, pages: single, motion: false, now: 1.05)
        #expect(writing.frame == .complete)

        writing.present(text, replacing: nil, pages: single, motion: true, now: 2)
        #expect(writing.isWriting)
        writing.finish()
        writing.finish()
        writing.advance(to: 2.05)
        #expect(!writing.isWriting)
        #expect(writing.frame == .complete)
        writing.present(text, replacing: nil, pages: single, motion: true, now: 3)
        #expect(writing.isWriting && writing.frame.elapsed == 0)
    }

    @Test func limitsUseRenderedGraphemesAndBoundTheWait() {
        let writing = AnswerWriting()
        let family = "👩‍👩‍👧‍👦"
        for text in ["", "A", family, "  ", "a\nb\nc\nd", String(repeating: "a", count: 121)] {
            writing.present(AttributedString(text), replacing: nil, pages: single, motion: true, now: 0)
            #expect(!writing.isWriting)
        }
        let pair = ReplyFormatting.render("**\(family)e\u{301}**")
        #expect(pair.characters.count == 2)
        writing.present(pair, replacing: nil, pages: single, motion: true, now: 0)
        #expect(writing.isWriting)
        let short = writing.frame.duration
        let longest = AttributedString(String(repeating: "文", count: 120))
        writing.present(longest, replacing: nil, pages: single, motion: true, now: 1)
        #expect(writing.frame.duration > short && writing.frame.duration < 1.1)
    }

    @Test func paginationAndCopyAlwaysUseTheSessionDocument() {
        let ink = DisplayInk()
        let writing = AnswerWriting()
        let pages = ["First **page**. ", "Second page."]
        let first = ReplyFormatting.render(pages[0])
        var copy = ""
        ink.copyAnswer = { copy = pages.joined() }
        writing.present(first, replacing: nil, pages: single, motion: true, now: 0)
        writing.advance(to: 0.04)
        ink.requestCopy()
        #expect(copy == "First **page**. Second page.")
        #expect(writing.isWriting)
        ink.pageCount = pages.count
        ink.turnPage = { [weak ink] delta in ink?.pageNumber += delta }
        writing.present(first, replacing: first, pages: AnswerPages(number: 0, count: 2),
                        motion: true, now: 0.05)
        #expect(!writing.isWriting)
        ink.requestPage(1)
        #expect(ink.pageNumber == 1)
        writing.present(ReplyFormatting.render(pages[1]), replacing: nil,
                        pages: AnswerPages(number: ink.pageNumber, count: ink.pageCount),
                        motion: true, now: 0.06)
        #expect(writing.frame == .complete)
        ink.requestPage(1)
        #expect(ink.pageNumber == 1)
        ink.requestPage(-1)
        #expect(ink.pageNumber == 0)
    }

    @Test func fullAttributedDocumentAndWrappingStayFixedAcrossFrames() {
        let value = ReplyFormatting.render("**Hello** 👋\n[Read more](https://example.com) about the next step.")
        let writing = AnswerWriting()
        let probe = NSHostingView(rootView: AnswerDocument(value: AttributedString()))
        probe.sizingOptions = [.intrinsicContentSize]
        let measured = AnswerDocument.fit(value, widthLimit: 165, in: probe)
        #expect(probe.rootView.width == 165)
        writing.present(value, replacing: nil, pages: single, motion: true, now: 0)
        let host = NSHostingView(rootView: AnswerDocument(value: value, width: probe.rootView.width,
                                                          writing: writing))
        host.sizingOptions = [.intrinsicContentSize]
        let size = host.intrinsicContentSize
        #expect(size.width == measured.width + 2 * AnswerPlacement.inset)
        #expect(size.height == measured.height + 2 * AnswerPlacement.inset)
        for time in [0.016, 0.05, 0.23, 0.44, 2.0] {
            writing.advance(to: time)
            host.invalidateIntrinsicContentSize()
            #expect(host.intrinsicContentSize == size)
            #expect(host.rootView.value == value)
            #expect(host.rootView.width == 165)
        }
        #expect(!writing.isWriting)
    }
}
#endif
