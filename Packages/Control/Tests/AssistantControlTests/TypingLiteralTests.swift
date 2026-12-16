import CoreGraphics
import Foundation
import Testing
@testable import AssistantControl

struct TypingLiteralTests {
    private let size = CGSize(width: 100, height: 100)

    @Test func streamedLiteralsRetainOriginalScalars() throws {
        // String equality would miss normalization or reordering of accents.
        let text = "\u{301} e\u{301}\u{323}  👩🏽\u{200D}💻 می\u{200C}روم क्\u{200D}ष  "
        let quoted = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
        let source = "text \(text)\ntype #1 \(quoted)\n"
        for repair in [false, true] {
            var stream = CommandStream(repairFormatting: repair)
            for scalar in source.unicodeScalars { try stream.append(String(scalar)) }
            let ready = try stream.takeReady(size: size, pointer: .zero)
            let finished = try stream.finish(size: size, pointer: .zero)
            for batch in [ready, finished] {
                #expect(batch.map(\.kind) == [.text, .text])
                #expect(batch.last?.options["operation"] == "type")
                for command in batch {
                    #expect(Array(command.text.utf8) == Array(text.utf8))
                }
            }
        }
    }

    @Test func escapedScalarsAndRepairedQuotesPreserveTheSameSpelling() throws {
        var stream = CommandStream(repairFormatting: true)
        try stream.append(#"type #1 "\u0301a\u200cb\u200dc""#)
        try stream.append("\ntype #1 “\u{301}a\u{200C}b\u{200D}c”")
        let commands = try stream.finish(size: size, pointer: .zero)
        #expect(commands.count == 2)
        for command in commands {
            #expect(Array(command.text.utf8) == Array("\u{301}a\u{200C}b\u{200D}c".utf8))
        }
    }

    @Test func rawAndEscapedControlsCannotEnterEitherTextPath() throws {
        let excluded = Array(0...31) + Array(127...159) + [0x200B, 0x2028, 0x2029, 0x202E, 0x2066, 0xFEFF]
        for value in excluded {
            let scalar = try #require(Unicode.Scalar(value))
            let escape = String(format: "\\u%04X", scalar.value)
            for source in ["text a\(scalar)b", "type #1 \"a\(escape)b\""] {
                #expect(throws: CommandError.self) {
                    try CommandParser.parse(source, size: size, pointer: .zero)
                }
            }
        }
    }

    @MainActor @Test func selectionAndKeyboardFallbackKeepExactUTF16() async throws {
        let emoji = "👩🏽\u{200D}💻"
        let limit = "e" + String(repeating: "\u{301}", count: 19)
        let prefix = limit + " می\u{200C}روم " + String(repeating: " ", count: 21)
        for units in [80, 81] {
            // Keep the final emoji whole even when it straddles unit 80.
            let text = prefix + String(repeating: "x", count: units - prefix.utf16.count - emoji.utf16.count) + emoji
            let quoted = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
            for source in ["text \(text)", "type #1 \(quoted)"] {
                let batch = try CommandParser.parse(source, size: size, pointer: .zero)
                let command = try #require(batch.first)
                for writable in [true, false] {
                    let device = RecordingDevice()
                    device.writable = writable
                    let input = try device.session(size: size)
                    defer { input.stop() }
                    try await input.execute(command)
                    #expect(device.selectionAttempts == (units == 80 ? [Array(text.utf16)] : []))
                    if writable && units == 80 {
                        #expect(device.payloads.isEmpty)
                    } else {
                        #expect(device.payloads.flatMap { $0 } == Array(text.utf16))
                        #expect(device.payloads.first == Array(limit.utf16))
                        #expect(device.payloads.last == Array(emoji.utf16))
                        #expect(device.payloads.contains(Array(repeating: UInt16(32), count: 20)))
                        #expect(device.payloads.allSatisfy { (1...20).contains($0.count) })
                    }
                }
            }
        }
    }

    @MainActor @Test func invalidSuffixCannotSendAPrefixEvenWhenBypassingParser() async throws {
        for length in [1, 81] {
            for tail in ["\t", "\n", "\u{202E}", String(repeating: "\u{301}", count: 20)] {
                let device = RecordingDevice()
                let input = try device.session(size: size)
                defer { input.stop() }
                var command = DesktopCommand(.text, line: 1)
                command.text = String(repeating: "a", count: length) + tail
                do {
                    try await input.execute(command)
                    Issue.record("Accepted invalid literal")
                } catch let error as DesktopInputFailure.AtLine {
                    #expect(error.reason == .invalid)
                }
                #expect(device.selectionAttempts.isEmpty && device.payloads.isEmpty)
            }
        }
    }
}

/// Captures only the UTF-16 passed to the two insertion paths. No system input.
@MainActor private final class RecordingDevice: DesktopInputDevice {
    var now = 0.0
    let doubleClickInterval = 0.5
    let interrupted = false
    var writable = true
    var selectionAttempts: [[UInt16]] = []
    var payloads: [[UInt16]] = []

    func session(size: CGSize) throws -> DesktopInput {
        let space = PictureSpace(displayID: 1, bounds: CGRect(origin: .zero, size: size), size: size)
        let input = DesktopInput(space: space, pointer: .zero, motion: "Instant", keyDelay: 0, pressMS: 0,
                                 symbolic: false, guardTarget: {}, cursor: { _, _, _ in }, device: self)
        try input.start()
        return input
    }

    func insertSelectionIfSupported(_ text: String) -> Bool {
        selectionAttempts.append(Array(text.utf16))
        return writable
    }
    func prepare(_ event: DesktopEvent, at point: CGPoint) throws -> DesktopPost {
        guard case let .key(_, down, literal?) = event else { throw DesktopInputFailure.invalid }
        return { _, _ in
            if down { self.payloads.append(Array(literal.utf16)) }
        }
    }
    func start(_ interrupt: @escaping @MainActor @Sendable () -> Void) {}
    func stop() {}
    func validate(_ space: PictureSpace, keyboard: Bool, literal: Bool, commandChord: Bool) {}
    func endText() {}
    func key(_ name: String) throws -> DesktopKey { throw DesktopInputFailure.key }
    func shortcut(_ name: String) throws -> DesktopKey { throw DesktopInputFailure.shortcut }
    func sleep(_ seconds: Double) async { now += seconds }
}
