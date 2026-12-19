#if SWIFT_PACKAGE
import Foundation
import Testing
@testable import DesktopAssistant

@MainActor struct VoicePreviewExpiryTests {
    @Test func lateVerificationCannotReacquireExpiredHold() async {
        let voice=VoiceSession()
        var holds=[Bool](),barges=0,previews=0
        voice.holdChanged={holds.append($0)}
        voice.onBarge={barges+=1}
        voice.onPreview={previews+=1}
        voice.receiveCaption("Cloudy, stop",final:false)

        // Expire while verification is suspended, then return a passing
        // result even if cancellation was requested.
        voice.personalSpeech={ [weak voice] _ in
            await voice?.recoverPreview(at:.now.advanced(by:.seconds(3)))
            return false
        }
        voice.enqueueCaption("Cloudy, stop now",final:false,audio:nil)
        await voice.waitForCaptions()

        #expect(holds==[true,false])
        #expect(barges==1)
        #expect(previews==1)
        #expect(!voice.hasNewerPreview(than:0))
    }

    @Test func expiryPreservesQueuedFinalAndLaterFinalForExpiredTurn() async {
        let voice=VoiceSession()
        voice.personalSpeech={_ in false}
        var holds=[Bool](),delivered=[String]()
        voice.holdChanged={holds.append($0)}
        voice.onWords={_,words in delivered.append(words)}

        // The replacement preview queues behind an unrelated older final.
        voice.enqueueCaption("Cloudy, open Notes",final:true,audio:nil)
        voice.receiveCaption("Cloudy, stop",final:false)
        voice.enqueueCaption("Cloudy, stop now",final:false,audio:nil)
        voice.recoverPreview(at:.now.advanced(by:.seconds(3)))
        #expect(holds==[true,false])
        await voice.waitForCaptions()
        #expect(delivered==["Cloudy, open Notes"])
        #expect(holds==[true,false])

        voice.enqueueCaption("Cloudy, stop now",final:true,audio:nil)
        await voice.waitForCaptions()
        #expect(delivered==["Cloudy, open Notes","Cloudy, stop now"])
        #expect(holds==[true,false])
    }
}
#endif
