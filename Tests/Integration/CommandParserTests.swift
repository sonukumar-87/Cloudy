#if SWIFT_PACKAGE
import AssistantControl
import CoreGraphics
import Foundation
import Testing

struct CommandParserTests {
    private let size = CGSize(width: 200, height: 120)
    private let pointer = CGPoint(x: 15, y: 30)

    private func parse(_ source: String) throws -> [DesktopCommand] {
        try CommandParser.parse(source, size: size, pointer: pointer)
    }

    private func rejected(_ source: String, line: Int? = nil) {
        do {
            _ = try parse(source)
            Issue.record("Accepted invalid fixture \(source.prefix(90))")
        } catch {
            #expect(error is LocalizedError)
            let description = error.localizedDescription
            #expect(description.hasPrefix("Line "))
            #expect(!description.contains("PRIVATE"))
            if let line { #expect(description.hasPrefix("Line \(line).")) }
        }
    }

    @Test func everyKind() throws {
        let table: [(DesktopCommand.Kind, String, String)] = [
            (.move, "move12,20 1", "move 200,0"),
            (.click, "click middle 2", "click primary"),
            (.drag, "drag +5,-1 5201", "drag 12,34 0.5"),
            (.scroll, "scroll-10,+20", "scroll 3.2"),
            (.press, "press F20", "press F21"),
            (.hold, "hold right_ctrl", "hold key middle"),
            (.hotkey, "hotkey toggle_voice_over", "hotkey PRIVATE"),
            (.text, "text go", "text"),
            (.sleep, "sleep20", "sleep -1"),
            (.wait, "wait 0.25", "wait nan"),
            (.stop, "stop", "stop now"),
            (.hangup, "hangup", "hangup 1"),
            (.release, "release", "release shift"),
            (.inspect, "inspect", "inspect here"),
            (.box, "box 1,2,5,6 red", "box 1,2,1,3"),
            (.fill, "fill 1,2,5,6 #00FF00FF", "fill 5,0,1,8"),
            (.rect, "rect1,2,5,6 fill orange stroke black width 1", "rect 1,2,5,6 fill #abc"),
            (.line, "line 1,2,4,2 blue", "line 0,0,0,0"),
            (.platter, "platter 1,2,5,6 tint white radius 0", "platter 1,2,5,6 radius -1"),
            (.circle, "circle 20,20,10 green", "circle 5,5,6"),
            (.arc, "arc 20,20,5,-90,45 purple", "arc 5,5,1,10,10"),
            (.polyline, "polyline 2,3 4,5 6,7 width 2", "polyline 1,2 1,2"),
            (.label, "label 2,3 yellow style caption2 : ok", "label 0,0 size 3 style headline : no"),
            (.canvas, "canvas open work", "canvas close desktop"),
            (.ink, "pen7 move @10000 30,40", "pen8 move 1,2"),
            (.angle, "angle-360", "angle 360.1"),
            (.confirm, "confirm 120 10,20", "confirm 100 +1,3"),
            (.cancelConfirmation, "cancelConfirmation", "cancelConfirmation please"),
            (.canvasList, "canvasList", "canvasList all"),
            (.clearAnnotations, "clearAnnotations", "clearAnnotations now"),
            (.activate, "activate 17", "activate 0"),
            (.dismiss, "dismiss task12", "dismiss -3"),
            (.finish, "finish All done.", "finish complete\nclick"),
            (.task, "task list active limit 10", "task list state unknown"),
            (.files, "files read task2/notes.md offset 0 limit 60", "files read ../PRIVATE"),
            (.history, "history windows limit 3 order ascending", "history items roles system")
        ]
        #expect(Set(table.map { $0.0 }) == Set(DesktopCommand.Kind.allCases))
        for (kind, valid, invalid) in table {
            let result = try parse(valid)
            #expect(result.map(\.kind) == [kind])
            #expect(result.first?.line == 1)
            rejected(invalid)
        }
    }

    @Test func directionalDisplayCommandsRequireOneExactDestinationAndReleasedInput() throws {
        for name in ["left-display", "right-display", "above-display", "below-display"] {
            let commands = try parse("window " + name)
            #expect(commands.count == 1 && commands.first?.kind == .hotkey)
            #expect(commands.first?.name == "window" && commands.first?.options["window"] == name)
            rejected("window " + name + " left")
            rejected("hold command\nwindow " + name + "\nrelease", line: 2)
        }
        for name in ["left display", "left-monitor", "up-display", "below", "right-display-2"] {
            rejected("window " + name)
        }
    }

    @Test func pointersAndHolds() throws {
        let commands = try parse("move +2,0 5200\ndrag 12,+3\nconfirm 1 8,9\nmove-1,-2\nclick\nclick right 2\nscroll15\nsleep")
        #expect(commands.map(\.line) == Array(1...8))
        #expect(commands.prefix(4).flatMap(\.points) == [
            CGPoint(x: 17, y: 0), CGPoint(x: 12, y: 3), CGPoint(x: 8, y: 9), CGPoint(x: 7, y: 7)
        ])
        #expect(commands.map(\.numbers) == [[5200], [], [1], [], [], [], [15, 0], [100]])
        #expect(commands[4].name == "left")
        #expect(commands[5].name == "right")
        #expect(commands[5].options["count"] == "2")
        let chord = try parse("hold left\nhold key left\nhold CMD\npress c\nrelease\ntext x\nconfirm cancel\nclear")
        #expect(chord[0].options["key"] == nil)
        #expect(chord[1].options["key"] == "true")
        #expect(chord[2].name == "cmd")
        #expect(chord.suffix(2).map(\.kind) == [.cancelConfirmation, .clearAnnotations])
        let digits = try parse("hold2\npress3\nrelease")
        #expect(digits.map(\.name) == ["2", "3", ""])
        for invalid in ["hold command", "press cmd", "text PRIVATE", "hotkey help", "confirm 123 5,6"] {
            rejected("hold CMD\n" + invalid, line: 2)
        }
        for invalid in ["hold left", "click", "drag 1,2", "text abc", "hotkey help", "confirm 1 2,3"] {
            rejected("hold left\n" + invalid, line: 2)
        }
    }

    @Test func malformedAndUnboundedInput() {
        for invalid in [
            "", "\n", "click\n\n", "click\r", "text a\rpress a", "text a\u{0}b", "text a\u{2028}b",
            "Click", "clickleft", "click 3", "presscommand", "hold key", "press a b", "original move 1,1",
            "move 1", "move 1,,2", "move 0,120", "move -16,0", "move 1,2 nan", "move +1,2 inf",
            "confirm 0 1,2", "confirm +1 -1,2", "confirm cancel 3", "wait -1", "wait 10000000000",
            "wait 1 2", "sleep 0x12", "scroll 3,", "scroll 2147483648", "scroll 1,2,3",
            "PRIVATE 1,2", "click; stop", "files", "task", "history", "activate 1 2",
            String(repeating: "inspect\n", count: 257), "text " + String(repeating: "x", count: 16380),
            String(repeating: "🙂", count: 16385)
        ] { rejected(invalid) }
        for bad in [CGSize.zero, CGSize(width: CGFloat.infinity, height: 3)] {
            do {
                _ = try CommandParser.parse("click", size: bad, pointer: pointer)
                Issue.record("Invalid frame accepted")
            } catch { #expect(error is LocalizedError) }
        }
    }

    @Test func repairOnlyRecognizesAnExactCurrentQuotedMenuPath() throws {
        let paths=["View › Zoom In","View › Zoom Out","Format › Café"]
        let line = #"menu #1 "View › Zoom In""#
        var stream=CommandStream(repairFormatting:true,menuPaths:paths)
        try stream.append("menu #1 \"View › Zoom")
        #expect(try stream.takeReady(size:size,pointer:pointer).isEmpty)
        try stream.append(" In\"\r\n")
        let ready=try stream.takeReady(size:size,pointer:pointer)
        let expected=try parse("menu #1")
        #expect(ready==expected)
        #expect(try stream.finish(size:size,pointer:pointer)==ready)
        for bad in [#"menu #2 "View › Zoom In""#,line+" and click",line+" ⌘=",
                    #"menu #1 "Zoom In""#,#"menu #01 "View › Zoom In""#,
                    #"menu #4 "View › Zoom In""#,"menu #3 \"Format › Cafe\u{301}\""] {
            var check=CommandStream(repairFormatting:true,menuPaths:paths)
            try check.append(bad)
            #expect(throws:CommandError.self) {try check.finish(size:size,pointer:pointer)}
        }
        for configured in [false,true] {
            var check=CommandStream(repairFormatting:configured,menuPaths:configured ? [] : paths)
            try check.append(line)
            #expect(throws:CommandError.self) {try check.finish(size:size,pointer:pointer)}
        }
        var literal=CommandStream(repairFormatting:true,menuPaths:paths)
        try literal.append("text "+line)
        #expect(try literal.finish(size:size,pointer:pointer).first?.text==line)
    }

    @Test func literalPayloads() throws {
        let text = "  e\u{301}  日本語 👩🏽‍💻 \"hello\" : click; $(echo x)  "
        let answer = "12 results  (all checked) — " + String(repeating: "🙂", count: 150)
        let commands = try parse("text \(text)\r\ntext   \r\nfinish \(answer)\r\n")
        #expect(commands.map(\.text) == [text, "  ", answer])
        #expect(Array(commands[0].text.utf8) == Array(text.utf8))
    }

    @Test func typingPreservesJoinersAndCombiningMarksAcrossStreamChunks() throws {
        let literal = "\u{301}  e\u{301} 👩🏽\u{200D}💻 می\u{200C}روم \"quoted\"  "
        let quoted = String(decoding: try JSONEncoder().encode(literal), as: UTF8.self)
        for repair in [false, true] {
            var stream = CommandStream(repairFormatting: repair)
            let source = "text \(literal)\ntype #1 \(quoted)\n"
            for scalar in source.unicodeScalars { try stream.append(String(scalar)) }
            let commands = try stream.takeReady(size: size, pointer: pointer)
            #expect(commands.map(\.kind) == [.text, .text])
            #expect(commands.last?.options["operation"] == "type")
            for command in commands {
                #expect(Array(command.text.utf8) == Array(literal.utf8))
            }
            let finished = try stream.finish(size: size, pointer: pointer)
            #expect(finished == commands)
        }
        var repaired = CommandStream(repairFormatting: true)
        try repaired.append("type #1 “\u{301}e\u{301} ”")
        let result = try repaired.finish(size: size, pointer: pointer)
        #expect(Array(result[0].text.utf8) == Array("\u{301}e\u{301} ".utf8))
        let escaped = try parse(#"type #1 "a\u200cb\u200dc\u0301""#)
        #expect(Array(escaped[0].text.utf8) == Array("a\u{200C}b\u{200D}c\u{301}".utf8))
    }

    @Test func typingRejectsControlsAndOversizedGraphemesInBothForms() throws {
        for value in ["\0", "\t", "\u{1B}", "\u{7F}", "\u{85}", "\u{2028}", "\u{2029}",
                      "\u{200B}", "\u{202E}", "\u{2066}", "\u{FEFF}"] {
            rejected("text a\(value)b")
            let scalar = try #require(value.unicodeScalars.first)
            let escape = String(format: "\\u%04X", scalar.value)
            rejected("type #1 \"a\(escape)b\"")
        }
        rejected(#"type #1 "a\nb""#)
        rejected(#"type #1 "a\rb""#)
        let limit = "e" + String(repeating: "\u{301}", count: 19)
        #expect(try parse("text \(limit)\ntype #1 \"\(limit)\"").count == 2)
        rejected("text \(limit)\u{301}")
        rejected("type #1 \"\(limit)\u{301}\"")
    }

    @Test func drawingMappingsAndOwnership() throws {
        let marks = try parse("""
        rect 20,20,80,60 red fill #00FF00 stroke blue width 1.5 id frame
        line 80,60,20,20 id frame
        platter 20,20,80,60 radius 80
        circle 20,20,10
        arc 40,40,30,-90,180
        label 3,4 style title1 font "Test Family" emphasized id name : hello: [[sf:checkmark.circle]]
        """)
        #expect(marks[0].points == [CGPoint(x: 20, y: 20), CGPoint(x: 80, y: 60)])
        #expect(marks[0].options == ["id": "frame", "color": "red", "fill": "#00FF00", "stroke": "blue", "width": "1.5"])
        #expect(marks[1].points == Array(marks[0].points.reversed()))
        #expect(marks[2].points == marks[0].points)
        #expect(marks[2].options["radius"].flatMap(Double.init) == 20)
        #expect(marks[3].points == [CGPoint(x: 20, y: 20)])
        #expect(marks[3].numbers == [10])
        #expect(marks[4].points == [CGPoint(x: 40, y: 40)])
        #expect(marks[4].numbers == [30, -90, 180])
        #expect(marks[5].options == ["style": "title1", "font": "Test Family", "emphasized": "true", "id": "name"])
        #expect(marks[5].text == "hello: [[sf:checkmark.circle]]")
        let boards = (1...32).map { "canvas open board\($0)" }.joined(separator: "\n")
        let full = try parse(boards)
        #expect(full.count == 32)
        rejected(boards + "\ncanvas open overflow", line: 33)
        rejected("canvas open work\ncanvas open work", line: 2)
        rejected("line 0,0,5,5 id x\ncanvas open board\ncircle 5,5,1 id x", line: 3)
        for invalid in [
            "label 1,2 font \"PRIVATE : text", "label 1,2 noColon", "label 1,2 style giant : x",
            "label 1,2 : " + String(repeating: "x", count: 2049), "label 1,2 3,4 : text",
            "circle 2,3,0", "rect 1,2,3,4 width 0", "line 0,0,1,1 fill red", "polyline 2,3 2,124",
            "line 2,3,4,5 width 1 width 2", "arc 2,2,1,20", "canvas open a b", "ink bogus move 1,2"
        ] { rejected(invalid) }
    }

    @Test func inkStateAndMappings() throws {
        let strokes = try parse("""
        ink pen2 move @1 20,30
        pen2 down
        pen2 move @10000 +5,-2
        pen2 up 30,32
        bg move 1,2
        bg down yellow 3
        bg up
        bg on #001122
        text1 red 14 2,3:hello: world
        bg off
        eraser 1,2 3,4
        selection 2,2 9,2 9,9 2,2
        selection copy
        selection paste 12,13
        selection cut
        """)
        #expect(strokes.allSatisfy { $0.kind == .ink })
        #expect(strokes[0].name == "pen2")
        #expect(strokes[2].numbers == [10000])
        #expect(strokes[2].points == [CGPoint(x: 25, y: 28)])
        #expect(strokes[3].options["gesture"] == "up")
        #expect(strokes[5].options == ["gesture": "down", "color": "yellow", "width": "3"])
        #expect(strokes[8].name == "text1")
        #expect(strokes[8].text == "hello: world")
        #expect(strokes[8].options["size"] == "14")
        #expect(strokes[10].options["gesture"] == "stroke")
        for invalid in [
            "pen move +1,2", "pen move @0 1,2", "pen move @10001 1,2", "pen down", "pen up",
            "pen move 0,0\npen down\npen2 move 2,3", "pen move 1,2\nclear\npen move +1,+2",
            "bg off red", "bg move 1,2\nbg down\nbg up 3,4", "selection copy 1,2",
            "selection move @20 1,2", "selection 0,0 0,8 8,8 8,0", "selection 1,1 1,1 1,1 1,1",
            "text1 1,2", "pen 1,2 3,4:PRIVATE"
        ] { rejected(invalid) }
    }

    @Test func tasksNotesAndHistory() throws {
        let summary = String(repeating: "é", count: 256)
        let commands = try parse("""
        task request 2 \(summary)
        task title 1 A new task
        task titleFromItem 1 item4
        task activate @2
        task queue 4
        task stop 1 pause
        task list state queued cursor A== after 2024-02-29 before task3 -- text here
        task task 1 previews 0
        task contextRemaining
        task newContext
        task files list task1 recursive
        files write notes.md This  is literal.
        files append task1/notes.md -- more
        files read task1/notes.md offset 2 limit 41
        files search limit 2 chars 0 -- a -- b
        task history windows order desc limit 2
        history items session 9 window 4 task 1 roles user,assistant types text,audio after 2026-01-01T12:01:00Z before item99
        history item 3 modalities audio,image,text
        """)
        #expect(commands[0].text == summary)
        #expect(commands[1].text == "A new task")
        #expect(commands[2].options["item"] == "item4")
        #expect(commands[6].options["limit"] == "20")
        #expect(commands[6].text == "text here")
        #expect(commands[10].kind == .files)
        #expect(commands[10].options["recursive"] == "true")
        #expect(commands[11].options["path"] == "notes.md")
        #expect(commands[11].text == "This  is literal.")
        #expect(commands[12].text == "more")
        #expect(commands[14].text == "a -- b")
        #expect(commands[15].kind == .history)
        #expect(commands[16].options["roles"] == "user,assistant")
        #expect(commands[17].options["modalities"] == "audio,image,text")
        for invalid in [
            "task request 2 \(summary)x", "task title 1 \(summary)x", "files search -- \(summary)x",
            "task request -1 no", "task title 1", "task stop 1 done",
            "task list limit 0", "task list after 2025-02-29", "task list active state queued",
            "task list before 2026-01-01T25:00:00Z", "task 3 previews -1", "task old 1",
            "files search abc", "files search -- ", "files search chars -1 -- x", "files read n.md offset -1",
            "files read n.md limit 0", "files list recursive recursive", "files write /tmp/file PRIVATE",
            "history items roles user,user", "history items session bad", "history item 3 audio,video",
            "history windows order reverse", "history items limit 1 limit 2", "history items before recent"
        ] { rejected(invalid) }
        for path in ["..", "/a", ".", "task1//a", "task0/a", "task2/../a", "file://x", "C:\\x", "~/x", "a\u{09}b"] {
            rejected("files read " + path)
        }
    }

    @Test func framedPatch() throws {
        let body = """
        *** Begin Patch
        *** Add File: notes.md
        +click
        *** Update File: task1/first.md
        *** Move to: task1/second.md
        @@ heading
         context
        -old
        +finish
        *** End of File
        *** Delete File: old.md
        *** End Patch
        """
        let source = "files patch\n\(body)\ninspect"
        var stream = CommandStream()
        var previews: [Int: String] = [:]
        stream.onDelta = { previews[$0, default: ""] += $1 }
        for scalar in source.unicodeScalars { try stream.append(String(scalar)) }
        let commands = try stream.finish(size: size, pointer: pointer)
        #expect(commands.map(\.kind) == [.files, .inspect])
        #expect(commands[0].name == "patch")
        #expect(commands[0].text == body)
        #expect(previews == [1: "files patch\n" + body, 14: "inspect"])
        #expect(commands[1].line == 14)
        rejected("files patch\n*** Begin Patch\n*** Add File: a.md\n+unfinished")
        for invalid in [
            "*** Add File: a\nclick", "*** Update File: n\n@@\n unchanged", "*** Delete File: ../PRIVATE",
            "*** Update File: task1/x\n*** Move to: task2/x\n@@\n+no", "*** Delete File: x\n*** Add File: x\n+duplicate"
        ] { rejected("files patch\n*** Begin Patch\n\(invalid)\n*** End Patch") }
    }

    @Test func streamLifecycle() throws {
        var events: [String] = []
        var stream = CommandStream()
        stream.onBegin = { events.append("begin \($0)") }
        stream.onDelta = { events.append("\($0) \($1)") }
        stream.onReady = { events.append("ready \($0.line)") }
        stream.onCancelled = { events.append("cancelled \($0)") }
        var failed = stream
        var cancelled = stream
        try stream.append("mo")
        try stream.append("ve1,2\r")
        try stream.append("\nfinish ")
        try stream.append("👌")
        #expect(events == ["begin 1", "1 mo", "1 ve1,2", "begin 2", "2 finish ", "2 👌"])
        let completed = try stream.finish(size: size, pointer: pointer)
        let whole = try parse("move1,2\nfinish 👌")
        #expect(completed == whole)
        stream.cancel()
        #expect(Array(events.suffix(2)) == ["ready 1", "ready 2"])
        events = []
        try failed.append("click\npress PRIVATE")
        do {
            _ = try failed.finish(size: size, pointer: pointer)
            Issue.record("Invalid tail committed")
        } catch { #expect(!error.localizedDescription.contains("PRIVATE")) }
        #expect(!events.contains(where: { $0.hasPrefix("ready") }))
        #expect(Array(events.suffix(2)) == ["cancelled 1", "cancelled 2"])
        events = []
        try cancelled.append("cl")
        cancelled.cancel()
        cancelled.cancel()
        #expect(events == ["begin 1", "1 cl", "cancelled 1"])
        do {
            try cancelled.append("ick")
            Issue.record("Cancelled stream accepted input")
        } catch { #expect(error is LocalizedError) }
        do {
            _ = try stream.finish(size: size, pointer: pointer)
            Issue.record("Committed the same stream twice")
        } catch { #expect(error is LocalizedError) }
    }
}
#endif
