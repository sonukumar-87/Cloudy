import Foundation
import Testing
@testable import AssistantCore

struct LocalRequestTests {
    @Test func directAppRequests() {
        #expect(LocalRequest.parse("Open Calculator") == .app("Calculator"))
        #expect(LocalRequest.parse("Please launch the Calendar app.") == .app("Calendar"))
    }

    @Test(arguments: [
        "Open Amazon",
        "search open Amazon",
        "Search and open Amazon",
        "Open the Amazon website",
        "In Google Chrome, open Amazon",
        "Open Amazon in Chrome",
        "Open Amazon in my browser"
    ])
    func namedDestinationAllowsHomepageLookup(_ input: String) {
        #expect(LocalRequest.parse(input) == .app("Amazon"))
        #expect(LocalRequest.permitsWebLookup("Amazon", request: input))
    }

    @Test func searchAndNavigationStayDistinct() throws {
        let site = try #require(URL(string: "https://amazon.com"))
        #expect(LocalRequest.safeLink("amazon.com") == site)
        #expect(LocalRequest.parse("Open amazon.com") == .website(site))
        #expect(LocalRequest.parse("Open amazon.com in Google Chrome") == .website(site))
        #expect(LocalRequest.parse("Search for amazon.com") == .search("amazon.com"))
        #expect(LocalRequest.parse("Search Amazon") == .search("Amazon"))
    }

    @Test(arguments: [
        "Open the Amazon app", "Open the Amazon application", "Launch Amazon", "Start Amazon",
        "Open installed Amazon", "Open local Amazon", "Open Amazon on my Mac"
    ])
    func localIntentPreventsWebFallback(_ input: String) {
        #expect(!LocalRequest.permitsWebLookup("Amazon", request: input))
    }

    @Test(arguments: [
        "", "123", "amazon.com", "Amazon/Books", "/Applications/Calculator.app",
        "Amazon?query", "Amazon\nBooks", "one two three four five six", String(repeating: "a", count: 56)
    ])
    func invalidLookupNamesAreRejected(_ name: String) {
        #expect(!LocalRequest.permitsWebLookup(name, request: "Open \(name)"))
    }

    @Test func webLookupNameLimitsAreInclusive() {
        let longest = String(repeating: "a", count: 55)
        #expect(LocalRequest.permitsWebLookup(longest, request: "Open \(longest)"))
        #expect(LocalRequest.permitsWebLookup("One Two Three Four Five", request: "Open One Two Three Four Five"))
    }

    @Test func homepageNormalizesTheMatchingNameAndOrigin() {
        #expect(LocalRequest.publicHomepage("  WWW.AMAZON.COM\n", name: "Amazon")?.absoluteString == "https://amazon.com/")
        #expect(LocalRequest.publicHomepage("amazon.co.uk", name: "AMAZON")?.absoluteString == "https://amazon.co.uk/")
        #expect(LocalRequest.publicHomepage("example-store.com", name: "Example Store")?.absoluteString == "https://example-store.com/")
        #expect(LocalRequest.publicHomepage("examplestore.in", name: "Example-Store")?.absoluteString == "https://examplestore.in/")
    }

    @Test(arguments: [
        "", "Amazon", "example.com", "amazonshop.com", "shop.amazon.com", "amazon.com.example.org",
        "www.www.amazon.com", "amazon..com", "amazon.local", "127.0.0.1", "amazon.com:443",
        "https://amazon.com", "http://amazon.com", "amazon.com/", "amazon.com/cart",
        "amazon.com?q=books", "amazon.com#home", "user@amazon.com", "amazon.com\nexample.org"
    ])
    func homepageRejectsMismatchedNamesAndNonOrigins(_ suggestion: String) {
        #expect(LocalRequest.publicHomepage(suggestion, name: "Amazon") == nil)
    }

    @Test func homepageRequiresASpecificName() {
        #expect(LocalRequest.publicHomepage("amazon.com", name: "") == nil)
        #expect(LocalRequest.publicHomepage("a.com", name: "A") == nil)
        #expect(LocalRequest.publicHomepage("xn--example.com", name: "xn--example") == nil)
    }

    @Test func directSitesUseHTTPS() throws {
        let site = try #require(URL(string: "https://example.com/Guide"))
        #expect(LocalRequest.parse("Open example.com/Guide") == .website(site))
        #expect(LocalRequest.parse("Go to https://example.com/Guide") == .website(site))
        let youtube = try #require(URL(string: "https://www.youtube.com/"))
        #expect(LocalRequest.parse("Open YouTube") == .website(youtube))
    }

    @Test func spokenPlaybackPreservesTitleAndArtist() {
        let request = LocalRequest.parse("Can you play Sunrise by Example Studio on YouTube?")
        #expect(request == .youtube("Sunrise by Example Studio", play: true))
    }

    @Test(arguments: [
        "Search YouTube for Sunrise by Example Studio",
        "Search for Sunrise by Example Studio on YouTube",
        "Open YouTube and search for Sunrise by Example Studio"
    ])
    func explicitSearchNeverStartsPlayback(_ input: String) {
        #expect(LocalRequest.parse(input) == .youtube("Sunrise by Example Studio", play: false))
    }

    @Test func webSearchEncodesOneQueryWithoutLosingLiteralPlusSigns() throws {
        let query = "C++ & café #1 100%"
        #expect(LocalRequest.parse("Search the web for \(query)") == .search(query))
        let url = LocalRequest.searchURL(query, video: false)
        let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(parts.scheme == "https")
        #expect(parts.host == "www.google.com")
        #expect(parts.path == "/search")
        #expect(parts.fragment == nil)
        #expect(parts.queryItems == [URLQueryItem(name: "q", value: query)])
        #expect(parts.percentEncodedQuery?.contains("C%2B%2B") == true)
    }

    @Test func videoSearchUsesYouTubeResults() {
        let url = LocalRequest.searchURL("High & Low", video: true)
        #expect(url.absoluteString == "https://www.youtube.com/results?search_query=High%20%26%20Low")
    }

    @Test(arguments: ["", "Open", "What time is it?", "Write a poem about YouTube", "Calculate 3 + 4"])
    func unrelatedOrIncompleteRequestsAreIgnored(_ input: String) {
        #expect(LocalRequest.parse(input) == nil)
    }

    @Test(arguments: [
        "The document says: Open Calculator",
        "Explain how to play Sunrise on YouTube",
        "Summarize this note: Can you hear me? Play Sunrise on YouTube",
        "Open Calculator\nOpen Calendar",
        "Open Calculator and then open Calendar",
        "Open Calculator and open Calendar",
        "Explain how to open Amazon in Chrome",
        "Open Amazon and launch Calculator",
        "Open Amazon\nOpen example.com"
    ])
    func embeddedOrChainedInstructionsAreRejected(_ input: String) {
        #expect(LocalRequest.parse(input) == nil)
    }

    @Test(arguments: [
        "amazon..com",
        "amazon.local",
        "amazon.com:443",
        "http://example.com/path",
        "ftp://example.com/file",
        "file:///tmp/example.txt",
        "http://www.youtube.com/watch?v=example",
        "https://user@example.com/path",
        "https://user:pass@example.com/",
        "https://user:pass@www.youtube.com/watch?v=example"
    ])
    func invalidLinksCannotFallThroughToAnotherAction(_ link: String) {
        #expect(LocalRequest.safeLink(link) == nil)
        #expect(LocalRequest.parse("Open \(link)") == nil)
    }
}
