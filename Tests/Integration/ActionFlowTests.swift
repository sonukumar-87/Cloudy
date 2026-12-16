import Foundation
import Testing
import AssistantControl
@testable import AssistantCore

struct ActionFlowTests {
    @Test func checkLocalRouteWithoutNetwork() throws {
        let name = try #require(InstalledApp.resolve("Calculator"))
        #expect(name.lastPathComponent == "Calculator.app")
        #expect(InstalledApp.resolve("../Calculator") == nil)
        #expect(InstalledApp.resolve("Calculator && echo") == nil)
        #expect(InstalledApp.resolve("unavailable__app") == nil)
    }

    @Test func knownTitleAndUnexpectedResults() throws {
        let link = try #require(URL(string:"https://www.youtube.com/watch?v=ABc123_4567&list=example"))
        let title = "Example Studio – Sunrise (Official Video)"
        let query = "Sunrise by Example Studio"
        #expect(YouTubeResults.match(title:title,link:link,query:query)?.absoluteString == "https://www.youtube.com/watch?v=ABc123_4567")
        #expect(YouTubeResults.match(title:"Sunrise by someone else",link:link,query:query) == nil)
        #expect(YouTubeResults.match(title:title,link:link,query:"official music video") == nil)
        for value in ["https://example.com/watch?v=ABc123_4567","https://www.youtube.com.example.com/watch?v=ABc123_4567",
                      "https://www.youtube.com/watch?v=ABc123_4567&v=ABc123_4568","https://www.youtube.com/watch?v=bad"] {
            let unsafe = try #require(URL(string:value))
            #expect(YouTubeResults.match(title:title,link:unsafe,query:query) == nil)
        }
    }

    @Test func onlyMeaningfulSpeechFollowedByFullPause() {
        var gate = SpeechPause()
        for _ in 0..<8 { #expect(gate.advance(level:0.6) == false) }
        for _ in 0..<200 { #expect(gate.advance(level:0.01) == false) }
        for _ in 0..<12 { #expect(gate.advance(level:0.5) == false) }
        for _ in 0..<15 { #expect(gate.advance(level:0) == false) }
        #expect(gate.advance(level:0.5) == false)
        for _ in 0..<17 { #expect(gate.advance(level:0.01) == false) }
        #expect(gate.advance(level:0) == true)
        for _ in 0..<25 { #expect(gate.advance(level:0) == false) }
        #expect(SettingsRegistry.rows["autoAsk"]?.initial == "1")
    }

    @Test func screenAttachmentRequiresExplicitImageAndNoTools() throws {
        let test = TextTrial(model:"vision",text:"Which option?",speed:"Standard",effort:nil,image:Data([0xff,0xd8,0xff,0xd9]))
        let json = try #require(try JSONSerialization.jsonObject(with:test.body()) as? [String:Any])
        let messages = try #require(json["input"] as? [[String:Any]])
        let content = try #require(messages.first?["content"] as? [[String:String]])
        #expect(content.count == 2)
        #expect(content.first?["text"] == "Which option?")
        #expect(content.last?["image_url"] == "data:image/jpeg;base64,/9j/2Q==")
        #expect(json["store"] as? Bool == false)
        #expect(json["tools"] == nil)
        let invalid = TextTrial(model:"vision",text:"test",speed:"Standard",effort:nil,image:Data([1]))
        #expect(throws:ComposerFailure.self) { try invalid.body() }
    }

    @Test func linksDisplayTheirTitleAndRejectLocalFiles() {
        let text = ReplyFormatting.render("Try [this video](https://www.youtube.com/watch?v=ABc123_4567) or [local](file:///tmp/example) or [unsafe](http://example.com)")
        #expect(String(text.characters) == "Try this video or local or unsafe")
        #expect(text.runs.compactMap(\.link).map(\.absoluteString) == ["https://www.youtube.com/watch?v=ABc123_4567"])
    }
}
