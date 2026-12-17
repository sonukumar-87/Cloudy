import Foundation
import Testing
@testable import AssistantCore

struct LocalSearchScopeTests {
    @Test(arguments: [
        "Search for “notes.pdf”","Search for tulips if the page is open",
        "Search for payroll in Notes","Search for invoices in Mail","Search for orchids in a new tab",
        "Search Google Drive for confidential payroll","Search Google Photos for receipts",
        "Search for invoices in Apple Mail","Search for invoices in Microsoft Outlook",
        "Search for it", "Search for the selected text", "Search for my clipboard",
        "Find YouTube in the document","Find Next in the document on Google",
        "Search for tulips on this page on YouTube","Search YouTube and open a link",
        "Find next", "Please find previous.", "Find the next match", "Find tulips",
        "Find ‘tulips’ in the selection", "Find tulips in the document", "Find tulips on the page",
        "Find tulips in the current tab", "Find tulips in the current folder", "Find next in Safari",
        "Search the page", "Search on this page", "Search the document",
        "Search this page for tulips", "Search in the current tab for tulips",
        "Search the document for tulips", "Search Notes for tulips",
        "Search for tulips on this page", "Search for tulips in the document",
        "Look up tulips in the selection", "Search for tulips without opening a browser"
    ])
    func localOrUnresolvedSearchDoesNotBecomeWebNavigation(_ request:String) {
        #expect(LocalRequest.parse(request) == nil)
    }

    @Test(arguments: [
        "Search for tulips and copy the result", "Search for tulips and summarize the first result",
        "Search for tulips, then compare prices", "Search for tulips then copy the result",
        "Search for tulips and then copy the result", "Search for tulips. Copy the result",
        "Search for tulips; copy the result", "Search for tulips AND paste",
        "Search for “tulips” and compare prices", "Search the web for tulips and copy the result",
        "Search for \"tulips\" then copy", "Search for \"tulips and copy the result",
        "Search for “tulips” and “copy”", "Find next and copy it", "Search YouTube for tulips then copy the link",
        "Open YouTube and search for tulips and copy the first link"
    ])
    func aSecondClauseOrUnbalancedQuoteDefersTheWholeRequest(_ request:String) {
        #expect(LocalRequest.parse(request) == nil)
    }

    @Test func completeQueriesKeepTheirDestinationsAndLiteralText() {
        for (text,query) in [
            ("Search the web for “YouTube”","YouTube"), ("Search for the history of art","the history of art"),
            ("Search for a recipe for pancakes","a recipe for pancakes"),
            ("Search Amazon","Amazon"), ("Search for amazon.com","amazon.com"),
            ("Search for tulips","tulips"), ("Search for weather in Paris","weather in Paris"),
            ("Look up lunar eclipses","lunar eclipses"), ("Find tulips on Google","tulips"),
            ("Search the web for C++ & café #1 100%","C++ & café #1 100%"),
            ("Search the web for “tulips and roses”","tulips and roses"),
            ("Search for \"black and white photos\"","black and white photos"),
            ("Please search for “open and then close”","open and then close"),
            ("Search for \"Find Next\"","Find Next"), ("Search Google for \"the page\"","the page")
        ] {
            #expect(LocalRequest.parse(text) == .search(query), Comment(rawValue:text))
        }
        #expect(LocalRequest.parse("Find tulips on YouTube") == .youtube("tulips",play:false))
        #expect(LocalRequest.parse("Search YouTube for tulips") == .youtube("tulips",play:false))
        #expect(LocalRequest.parse("Open YouTube and search for tulips") == .youtube("tulips",play:false))
    }
}
