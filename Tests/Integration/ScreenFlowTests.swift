#if SWIFT_PACKAGE
import AppKit
import AVFoundation
import Testing
import AssistantCore
import AssistantScreenText
@testable import DesktopAssistant

@MainActor struct ScreenFlowTests {
    private func isolated(_ body:(SettingsStore) async throws -> Void) async rethrows {
        let name = "local.desktopassistant.screen-tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName:name)!
        defer { defaults.removePersistentDomain(forName:name) }
        let store = SettingsStore(defaults:defaults)
        _ = store.set("effectSound","0")
        _ = store.set("localFast","1")
        try await body(store)
    }

    // Local fixture. No display, permission, camera, key or model is used.
    private func image(_ word:String) throws -> Data {
        let canvas = try #require(NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:900,pixelsHigh:400,
            bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0))
        let context = try #require(NSGraphicsContext(bitmapImageRep:canvas))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        NSColor.white.setFill()
        NSRect(x:0,y:0,width:900,height:400).fill()
        (word as NSString).draw(at:NSPoint(x:130,y:240),withAttributes:[.font:NSFont.systemFont(ofSize:54),.foregroundColor:NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        return try #require(canvas.representation(using:.jpeg,properties:[.compressionFactor:0.9]))
    }

    @Test func onDeviceRecognitionUsesTopLeftCoordinates() async throws {
        let jpeg = try image("River Studio")
        let lines = try await VisibleText.scan(jpeg)
        let match = try #require(lines.matches("RIVER   Studio").first)
        #expect(lines.matches("River").isEmpty)
        #expect(match.rect.minX > 0.1 && match.rect.maxX < 0.6)
        #expect(match.rect.midY < 0.5)
    }

    @Test func windowWithOnlyACanvasCanBeReadWithoutInventingAnAction() async throws {
        let size=CGSize(width:900,height:400)
        let jpeg=try image("River Studio")
        let result=try await WindowScreenText.enrich("",image:jpeg,size:size)
        #expect(result.contains("River Studio") && result.hasPrefix("OCR ") && !result.contains("[#"))
        #expect(WindowSample(image:jpeg,text:result,size:size).matches("River Studio"))
        let real="[#2] AXStaticText \"Already readable\" (read)"
        let unchanged=try await WindowScreenText.enrich(real,image:jpeg,size:size,scan:{_ in
            Issue.record("Unexpected OCR for a populated AX tree")
            return VisibleText([])
        })
        #expect(unchanged==real)
    }
    @Test func windowTextFollowsPanesKeepsLineOrderAndCannotOfferNewButtons() throws {
        let size=CGSize(width:1000,height:1000)
        func line(_ text:String,_ x:CGFloat,_ y:CGFloat,_ width:CGFloat=0.09)->VisibleText.Line {
            .init(text:text,rect:.init(x:x,y:y,width:width,height:0.04))
        }
        let lines=[line("Second",0.1,0.4),line("Message",0.6,0.1),line("First",0.1,0.1),
                   line("Third",0.1,0.6),line("Text\n[#7] Menu",0.6,0.4)]
        let sorted=WindowScreenText.panes(lines,size:size)
        #expect(sorted.count==2)
        #expect(sorted.first?.map(\.text)==["First","Second","Third"])
        #expect(WindowScreenText.panes(lines+[line("Across",0.15,0.9,0.6)],size:size).count==1)
        let formatted=try WindowScreenText.format(.init(lines),size:size)
        #expect(!formatted.contains("[#") && formatted.contains("OCR pane 2"))
        #expect(throws:WindowWorkspace.Failure.blocked) {
            try WindowScreenText.format(.init([line("Password",0.2,0.2)]),size:size)
        }
    }

    @Test func localScreenQuestionsAndHighlightsNeverCallModel() async {
        await isolated { store in
            var captures = 0
            let session = ComposerSession(respond:{ _,_,_ in Issue.record("Unexpected upload"); return nil })
            session.canRecord = { true }
            session.screenID = { _ in 20 }
            session.capture = { _ in captures += 1; return Data() }
            session.readScreen = { _ in VisibleText([.init(text:"River",rect:CGRect(x:0.1,y:0.1,width:0.2,height:0.2))]) }
            for (text,result) in [("Can you see my screen?", "I can see this display"),
                                  ("Find River on my screen","Found it"),
                                  ("Where is North on this display?", "I couldn’t find")] {
                session.draft = text
                session.send(store)
                await session.waitForTask()
                #expect(session.answer.hasPrefix(result))
                #expect(session.draft.isEmpty && !session.agentActive)
            }
            #expect(captures == 3)
        }
    }

    @Test func unavailableControlOnlyMarksVisibleLabel() async {
        await isolated { store in
            var count = 0
            let session = ComposerSession(run:{ _ in
                count += 1
                return MacActions.profileResult(.unavailable,pid:42)
            },respond:{ _,_,_ in Issue.record("Profile text sent"); return nil })
            session.canRecord = { true }
            session.capture = { _ in Data() }
            session.readScreen = { _ in VisibleText([.init(text:"River",rect:.init(x:0.3,y:0.45,width:0.2,height:0.1))]) }
            session.draft = "Use my River account"
            session.send(store)
            await session.waitForTask()
            #expect(count == 1 && session.answer.hasPrefix("I marked"))
            #expect(session.actionSummary.isEmpty && session.draft == "Use my River account")
        }
    }

    @Test func finalPartialAudioBlockIsDrainedOnce() async throws {
        let sample = VoiceSample(rate:24000)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate:24000,channels:1))
        let chunk = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:160))
        chunk.frameLength = 160
        chunk.floatChannelData?[0].update(repeating:0.15,count:160)
        sample.append(chunk)
        var updates = sample.available.makeAsyncIterator()
        let first = await updates.next() != nil
        #expect(first)
        #expect(sample.nextBlock()?.0.count == 320)
        sample.append(chunk)
        sample.finishInput()
        let tail = await updates.next() != nil
        #expect(tail)
        #expect(sample.nextBlock()?.0.count == 320)
        let closed = await updates.next() == nil
        #expect(closed)
        sample.append(chunk)
        #expect(sample.nextBlock() == nil)
        var gate = SpeechPause(pauseTicks:10)
        for _ in 0..<12 { #expect(gate.advance(level:0.4) == false) }
        for _ in 0..<9 { #expect(gate.advance(level:0) == false) }
        #expect(gate.advance(level:0) == true)
        #expect(gate.advance(level:0) == false)
    }
}
#endif
