#if SWIFT_PACKAGE
import AssistantControl
import AssistantCore
import Foundation
import SwiftUI
import Testing
@testable import DesktopAssistant

/// Model transitions and synthetic geometry only. No application, panel, input or audio session.
@MainActor struct FeatureSweep2Tests {
    @Test func launcherKeepsItsPaintedTopOnTheChosenDisplay() {
        // ShortcutPanel reserves ten points above the first painted surface.
        let displays = [
            CGRect(x: -1512, y: 78, width: 1512, height: 890),
            CGRect(x: 63, y: -899, width: 1371, height: 840),
            CGRect(x: -421, y: -322, width: 420, height: 310)
        ]
        for screen in displays {
            for gap: CGFloat in [0, 12, 120] {
                let host = ShortcutPanel.envelope(visible: screen, gap: gap)
                let paintedTop = host.maxY - 10
                #expect(abs(host.midX - screen.midX) <= 0.5)
                #expect(abs(screen.maxY - paintedTop - gap) <= 0.5)
                #expect(host.minX >= screen.minX && host.maxX <= screen.maxX)
                #expect(host.minY >= screen.minY && host.width >= ComposerOption.width)
            }
        }
    }

    @Test func repeatedMenuEscapePreservesDraftAndOnlyThenHides() {
        let session = ComposerSession()
        let draft = "Cafe\u{301}  delivery\n箱 03 · सोमवार"
        session.draft = draft
        session.measureText(55.2)
        let height = session.editorHeight
        var hides = 0
        var layouts = 0
        session.hide = { hides += 1 }
        session.relayout = { layouts += 1 }
        for _ in 0..<10 {
            session.hint("Voice input")
            session.showOptions(true)
            #expect(session.optionsOpen && session.hoverTip == nil)
            session.selectedOption = .settings
            session.speedTarget = .fast
            session.escape()
            #expect(!session.optionsOpen && session.selectedOption == nil && session.speedTarget == nil)
            #expect(hides == 0 && !session.busy)
        }
        #expect(layouts == 20)
        session.escape()
        #expect(hides == 1)
        #expect(session.editorHeight == height)
        #expect(Array(session.draft.utf8) == Array(draft.utf8))
    }

    @Test func modelRowsProtectLongLabelsAndStackOnSmallWindows() throws {
        // Exercise the actual layout with different intrinsic heights in each
        // column. Neither row may be shorter than its taller provider option.
        func renderedHeight(_ width: CGFloat) throws -> Int {
            let grid = ProviderGrid {
                Color.blue.frame(height: 96)
                Color.orange.frame(height: 124)
                Color.purple.frame(height: 120)
                Color.green.frame(height: 96)
            }.frame(width: width).fixedSize(horizontal: false, vertical: true)
            let renderer = ImageRenderer(content: grid)
            renderer.scale = 1
            let image = try #require(renderer.cgImage)
            #expect(image.width == Int(width))
            return image.height
        }
        #expect(try renderedHeight(363) == 124 + 10 + 120)
        #expect(try renderedHeight(318) == 96 + 124 + 120 + 96 + 30)
    }

    @Test func motionOffShowsThePillImmediatelyEvenDuringEntry() throws {
        // Compare opaque coverage rather than depending on font or icon pixels.
        // A hidden arrival pill still occupies its full layout rectangle.
        func coverage(entering: Bool, level: Double) throws -> Int {
            let pill = CloudActivity(title: "Review", recording: true, complete: false,
                                     level: level, motion: false, expand: {}, stop: {},
                                     enteringFromBar: entering)
            let renderer = ImageRenderer(content: pill.fixedSize())
            renderer.scale = 2
            let image = try #require(renderer.cgImage)
            let width = image.width
            let height = image.height
            let context = try #require(CGContext(data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            let buffer = try #require(context.data)
            let bytes = Data(bytes: buffer, count: width * height * 4)
            return stride(from: 3, to: bytes.count, by: 4).filter { bytes[$0] >= 240 }.count
        }
        let rest = try coverage(entering: false, level: 0)
        let initial = try coverage(entering: true, level: 1)
        #expect(rest > 0)
        #expect(abs(initial - rest) <= rest / 100)
    }

    @Test func dockReactionFiresOnlyOnActivityEdges() {
        let session = ComposerSession()
        var reactions = 0
        session.dockReaction = { reactions += 1 }
        for cycle in 1...20 {
            session.mode = .waiting
            session.mode = .waiting
            session.mode = .answering
            #expect(reactions == cycle * 3 - 2)
            session.mode = .draft
            session.mode = .draft
            session.mode = .recording
            session.mode = .recording
            session.mode = .transcribing
            session.mode = .draft
            #expect(reactions == cycle * 3)
        }
    }

    @Test func cursorClampsOffscreenHomeAndPreservesRetinaTarget() {
        let screen = CGRect(x: -1440, y: 180, width: 1440, height: 900)
        let bounds = CGRect(x: -1440, y: -120, width: 1440, height: 900)
        for scale: CGFloat in [1, 2] {
            let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
            let space = PictureSpace(displayID: 9, bounds: bounds, size: size)
            let pixel = CGPoint(x: 101.5 * scale, y: 202.5 * scale)
            let anchor = AgentCursor.anchor(pixel, space: space, screen: screen)
            #expect(anchor == CGPoint(x: -1338.5, y: 877.5))
            let outside = CGPoint(x: screen.maxX + 80, y: screen.minY - 120)
            let clamped = CursorFlight.picture(outside, space: space, screen: screen)
            #expect(space.contains(clamped))
            #expect(clamped.x == size.width.nextDown && clamped.y == size.height.nextDown)
            let opposite = CGPoint(x: screen.minX - 80, y: screen.maxY + 120)
            let origin = CursorFlight.picture(opposite, space: space, screen: screen)
            #expect(origin == .zero)
        }
    }
}
#endif
